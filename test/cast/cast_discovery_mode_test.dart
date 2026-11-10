import 'dart:io';

import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_lan_permission.dart';
import 'package:flutter_test/flutter_test.dart';

const _granted = CastLanCapabilities(
  multicastEntitlement: true,
  localNetwork: CastLocalNetworkStatus.granted,
);
const _entitledUndetermined = CastLanCapabilities(
  multicastEntitlement: true,
  localNetwork: CastLocalNetworkStatus.undetermined,
);
const _entitledDenied = CastLanCapabilities(
  multicastEntitlement: true,
  localNetwork: CastLocalNetworkStatus.denied,
);
const _entitlementMissing = CastLanCapabilities(
  multicastEntitlement: false,
  localNetwork: CastLocalNetworkStatus.granted,
);

void main() {
  group('selectDiscoveryMode truth table (TR-15.1 / NFR-7)', () {
    test('non-iOS platforms always use physical LAN discovery', () {
      expect(
        selectDiscoveryMode(isIOS: false, capabilities: _granted),
        CastDiscoveryMode.physicalLan,
      );
      // Android has neither gate: even a denied-looking snapshot must not
      // downgrade it (the wrapper itself reports unrestricted in production).
      expect(
        selectDiscoveryMode(isIOS: false, capabilities: _entitledDenied),
        CastDiscoveryMode.physicalLan,
      );
    });

    test('iOS enters physical mode only when both gates pass', () {
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _granted),
        CastDiscoveryMode.physicalLan,
      );
    });

    test('iOS denied or undetermined local network falls back to loopback',
        () {
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitledUndetermined),
        CastDiscoveryMode.loopbackOnly,
      );
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitledDenied),
        CastDiscoveryMode.loopbackOnly,
      );
    });

    test(
        'iOS granted without multicast entitlement uses unicast subnet sweep '
        '(no Apple approval needed)', () {
      // Unicast M-SEARCH only needs the Local Network privacy grant, so the
      // missing multicast entitlement must not hide real TVs behind loopback.
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitlementMissing),
        CastDiscoveryMode.physicalLanUnicast,
      );
    });

    test('debug override wins over every platform/permission combination',
        () {
      // Force physical while iOS is blocked (debug-only escape hatch).
      expect(
        selectDiscoveryMode(
          isIOS: true,
          capabilities: _entitledDenied,
          debugOverride: CastDiscoveryMode.physicalLan,
        ),
        CastDiscoveryMode.physicalLan,
      );
      // Force the unicast sweep while multicast would otherwise be selected.
      expect(
        selectDiscoveryMode(
          isIOS: true,
          capabilities: _granted,
          debugOverride: CastDiscoveryMode.physicalLanUnicast,
        ),
        CastDiscoveryMode.physicalLanUnicast,
      );
      // Force loopback on a platform that would otherwise go physical.
      expect(
        selectDiscoveryMode(
          isIOS: false,
          capabilities: _granted,
          debugOverride: CastDiscoveryMode.loopbackOnly,
        ),
        CastDiscoveryMode.loopbackOnly,
      );
    });
  });

  group('ipv4Slash24Hosts', () {
    test('enumerates every usable /24 host except the phone itself', () {
      final hosts =
          ipv4Slash24Hosts(InternetAddress('192.168.1.37'));
      expect(hosts, hasLength(253));
      expect(hosts, isNot(contains('192.168.1.37')));
      expect(hosts, isNot(contains('192.168.1.0')));
      expect(hosts, isNot(contains('192.168.1.255')));
      expect(hosts.first, '192.168.1.1');
      expect(hosts.last, '192.168.1.254');
      // Every entry is a unique address in the same /24.
      expect(hosts.toSet(), hasLength(253));
      expect(
        hosts.every((host) => host.startsWith('192.168.1.')),
        isTrue,
      );
    });

    test('works at octet boundaries and keeps numeric ordering', () {
      final hosts = ipv4Slash24Hosts(InternetAddress('10.0.0.1'));
      expect(hosts.first, '10.0.0.2');
      expect(hosts, containsAll(<String>['10.0.0.254', '10.0.0.2']));
      expect(hosts, isNot(contains('10.0.0.1')));
    });

    test('returns an empty list for non-IPv4 or malformed addresses', () {
      expect(ipv4Slash24Hosts(InternetAddress('::1')), isEmpty);
      expect(
        ipv4Slash24Hosts(InternetAddress('2001:db8::1')),
        isEmpty,
      );
    });
  });

  group('castSweepPrefixLength', () {
    test('10/8 office addresses expand to /22 so sweeps cross /24 blocks', () {
      // Office LAN from TR-20.5: phone 10.3.71.x, renderer 10.3.70.x — a
      // hardcoded /24 can never reach the adjacent fourth-octet block.
      expect(castSweepPrefixLength(InternetAddress('10.3.71.242')), 22);
      expect(castSweepPrefixLength(InternetAddress('10.0.0.1')), 22);
      expect(castSweepPrefixLength(InternetAddress('10.255.255.254')), 22);
    });

    test('home and other address ranges keep the conservative /24 default',
        () {
      expect(castSweepPrefixLength(InternetAddress('192.168.1.37')), 24);
      expect(castSweepPrefixLength(InternetAddress('172.16.5.9')), 24);
      expect(castSweepPrefixLength(InternetAddress('172.31.255.254')), 24);
      // Carrier-grade NAT space is not part of this project's office layout.
      expect(castSweepPrefixLength(InternetAddress('100.64.0.1')), 24);
    });

    test('non-IPv4 input falls back to the /24 default', () {
      expect(castSweepPrefixLength(InternetAddress('::1')), 24);
    });
  });

  group('ipv4SubnetHosts', () {
    test(
        'adaptive /22 for a 10/8 address reaches the neighbouring /24 block '
        '(TR-20.5 office layout)', () {
      final hosts = ipv4SubnetHosts(InternetAddress('10.3.71.242'));
      // /22 holds 1024 addresses; exclude network, broadcast and self.
      expect(hosts, hasLength(1021));
      expect(hosts.first, '10.3.68.1');
      expect(hosts.last, '10.3.71.254');
      // The Mac fake TV lives in the adjacent 10.3.70.0/24 block.
      expect(hosts, contains('10.3.70.52'));
      expect(hosts, isNot(contains('10.3.68.0')));
      expect(hosts, isNot(contains('10.3.71.255')));
      expect(hosts, isNot(contains('10.3.71.242')));
      expect(hosts.toSet(), hasLength(1021));
    });

    test('explicit /24 enumeration is identical to ipv4Slash24Hosts', () {
      final address = InternetAddress('192.168.1.37');
      expect(
        ipv4SubnetHosts(address, prefixLength: 24),
        ipv4Slash24Hosts(address),
      );
    });

    test('prefixes wider than /20 are clamped to the probe-volume cap', () {
      final hosts = ipv4SubnetHosts(
        InternetAddress('10.0.0.7'),
        prefixLength: 16,
      );
      // Clamped to /20: 4096 addresses minus network, broadcast and self.
      expect(hosts, hasLength(4093));
      expect(hosts.first, '10.0.0.1');
      expect(hosts.last, '10.0.15.254');
      expect(hosts, isNot(contains('10.0.0.0')));
      expect(hosts, isNot(contains('10.0.15.255')));
      expect(hosts, isNot(contains('10.0.0.7')));
    });

    test('prefixes narrower than /30 are clamped to /30', () {
      final hosts = ipv4SubnetHosts(
        InternetAddress('192.168.1.5'),
        prefixLength: 32,
      );
      // /30 block .4-.7: usable .5 and .6, minus self .5.
      expect(hosts, ['192.168.1.6']);
    });

    test('returns an empty list for non-IPv4 or malformed addresses', () {
      expect(ipv4SubnetHosts(InternetAddress('::1')), isEmpty);
      expect(ipv4SubnetHosts(InternetAddress('2001:db8::1')), isEmpty);
    });
  });

  group('selectPreferredLanIPv4', () {
    test(
        'prefers the Wi-Fi interface even when a virtual interface address '
        'enumerates first (TR-20.5 device layout)', () {
      // The office iPhone enumerates a tunnel/hotspot-style 192.168.50.21
      // before the real en0 Wi-Fi address 10.3.71.144; a blind "first IPv4"
      // policy made both the sweep and the media exit unreachable.
      final selected = selectPreferredLanIPv4([
        LanInterfaceCandidate('utun4', [
          InternetAddress('192.168.50.21'),
        ]),
        LanInterfaceCandidate('en0', [
          InternetAddress('10.3.71.144'),
        ]),
        LanInterfaceCandidate('pdp_ip0', [
          InternetAddress('100.64.10.2'),
        ]),
      ]);
      expect(selected?.address, '10.3.71.144');
    });

    test('ignores loopback and link-local addresses on a physical interface',
        () {
      final selected = selectPreferredLanIPv4([
        LanInterfaceCandidate('en0', [
          InternetAddress('127.0.0.1'),
          InternetAddress('169.254.17.9'),
          InternetAddress('192.168.8.31'),
        ]),
      ]);
      expect(selected?.address, '192.168.8.31');
    });

    test('Android wlan0/eth0 beat cellular and tunnel interfaces', () {
      final selected = selectPreferredLanIPv4([
        LanInterfaceCandidate('rmnet_data0', [InternetAddress('10.0.0.9')]),
        LanInterfaceCandidate('wlan0', [InternetAddress('192.168.1.7')]),
        LanInterfaceCandidate('tun0', [InternetAddress('172.16.4.4')]),
      ]);
      expect(selected?.address, '192.168.1.7');

      final wired = selectPreferredLanIPv4([
        LanInterfaceCandidate('eth0', [InternetAddress('192.168.2.18')]),
        LanInterfaceCandidate('pdp_ip0', [InternetAddress('10.1.1.1')]),
      ]);
      expect(wired?.address, '192.168.2.18');
    });

    test('prefers an RFC1918 private address over a public one on the same '
        'interface', () {
      final selected = selectPreferredLanIPv4([
        LanInterfaceCandidate('en0', [
          InternetAddress('203.0.113.7'),
          InternetAddress('192.168.1.2'),
        ]),
      ]);
      expect(selected?.address, '192.168.1.2');
    });

    test('falls back to an unknown but usable interface when no physical '
        'tier exists', () {
      final selected = selectPreferredLanIPv4([
        LanInterfaceCandidate('custom0', [InternetAddress('10.44.2.9')]),
      ]);
      expect(selected?.address, '10.44.2.9');
    });

    test('returns null when every interface is virtual, loopback or empty',
        () {
      expect(
        selectPreferredLanIPv4([
          LanInterfaceCandidate('utun0', [InternetAddress('192.168.50.21')]),
          LanInterfaceCandidate('awdl0', [InternetAddress('169.254.5.5')]),
          LanInterfaceCandidate('lo0', [InternetAddress('127.0.0.1')]),
        ]),
        isNull,
      );
      expect(selectPreferredLanIPv4([]), isNull);
      expect(
        selectPreferredLanIPv4([
          LanInterfaceCandidate('en0', []),
        ]),
        isNull,
      );
    });

    test('respects enumeration order among same-tier same-class candidates',
        () {
      final first = selectPreferredLanIPv4([
        LanInterfaceCandidate('en0', [InternetAddress('192.168.1.10')]),
        LanInterfaceCandidate('en1', [InternetAddress('192.168.1.11')]),
      ]);
      expect(first?.address, '192.168.1.10');
    });

    test('defaultLanIPv4 adapter returns null or a usable global IPv4',
        () async {
      // Host-dependent smoke test: the adapter must map the real OS list
      // through the selector without throwing and never return loopback.
      final address = await defaultLanIPv4();
      if (address != null) {
        expect(address.type, InternetAddressType.IPv4);
        expect(address.isLoopback, isFalse);
        expect(address.isLinkLocal, isFalse);
      }
    });
  });

  group('defaultSsdpTargetsForMode', () {
    test('physical mode probes both the multicast group and loopback', () {
      final targets = defaultSsdpTargetsForMode(
        CastDiscoveryMode.physicalLan,
      );
      expect(targets.map((t) => t.host), [
        '239.255.255.250',
        '127.0.0.1',
      ]);
      expect(targets.map((t) => t.port), [1900, 19001]);
    });

    test('loopback mode probes the on-device virtual TV only', () {
      final targets = defaultSsdpTargetsForMode(
        CastDiscoveryMode.loopbackOnly,
      );
      expect(targets.map((t) => t.host), ['127.0.0.1']);
      expect(targets.single.port, 19001);
    });

    test('unicast-sweep mode keeps the loopback probe only (sweep is '
        'separate and never touches the multicast group)', () {
      final targets = defaultSsdpTargetsForMode(
        CastDiscoveryMode.physicalLanUnicast,
      );
      expect(targets.map((t) => t.host), ['127.0.0.1']);
      expect(targets.single.port, 19001);
    });
  });
}
