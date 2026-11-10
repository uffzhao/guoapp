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

    test('iOS falls back to loopback-only when any gate is missing', () {
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitledUndetermined),
        CastDiscoveryMode.loopbackOnly,
      );
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitledDenied),
        CastDiscoveryMode.loopbackOnly,
      );
      expect(
        selectDiscoveryMode(isIOS: true, capabilities: _entitlementMissing),
        CastDiscoveryMode.loopbackOnly,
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
  });
}
