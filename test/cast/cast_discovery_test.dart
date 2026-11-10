import 'dart:async';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_lan_permission.dart';
import 'package:duanju_app/cast/cast_protocol.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSsdp implements CastSsdpTransport {
  final StreamController<SsdpReply> controller =
      StreamController<SsdpReply>.broadcast();
  int searches = 0;
  bool disposed = false;
  Object? replyError;

  @override
  CastDiscoveryMode mode = CastDiscoveryMode.physicalLan;

  void emit(String data) {
    if (replyError != null) {
      controller.addError(replyError!);
    } else {
      controller.add(SsdpReply(data));
    }
  }

  @override
  Stream<SsdpReply> get replies => controller.stream;

  @override
  void search({String st = mediaRendererDeviceType, int mx = 2}) => searches++;

  @override
  Future<void> dispose() async {
    disposed = true;
    await controller.close();
  }
}

class _FakePermission extends CastLanPermission {
  _FakePermission({
    required this.isIOSValue,
    this.capabilitiesResult = CastLanCapabilities.unrestricted,
    this.capabilitiesError,
    this.requestError,
  }) : super(isIOS: isIOSValue);

  final bool isIOSValue;
  CastLanCapabilities capabilitiesResult;
  CastLocalNetworkStatus requestResult = CastLocalNetworkStatus.granted;
  Object? capabilitiesError;
  Object? requestError;
  int capabilitiesCalls = 0;
  int requestCalls = 0;
  final List<CastDiscoveryMode> factoryModes = <CastDiscoveryMode>[];

  @override
  Future<CastLanCapabilities> capabilities() async {
    capabilitiesCalls++;
    final error = capabilitiesError;
    if (error != null) throw error;
    return capabilitiesResult;
  }

  @override
  Future<CastLocalNetworkStatus> requestLocalNetwork() async {
    requestCalls++;
    final error = requestError;
    if (error != null) throw error;
    return requestResult;
  }
}

String _reply(String location) => [
      'HTTP/1.1 200 OK',
      'ST: $mediaRendererDeviceType',
      'USN: uuid:tv-1::$mediaRendererDeviceType',
      'LOCATION: $location',
      '',
      '',
    ].join('\r\n');

String _description(String friendly, String udn) => '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>$mediaRendererDeviceType</deviceType>
<friendlyName>$friendly</friendlyName><UDN>$udn</UDN>
<serviceList>
<service><serviceType>$avTransportServiceType</serviceType>
<controlURL>/control/avtransport</controlURL></service>
<service><serviceType>$renderingControlServiceType</serviceType>
<controlURL>/control/rendering</controlURL></service>
</serviceList></device></root>''';

const _mediaServerXml = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
<friendlyName>NAS</friendlyName><UDN>uuid:nas</UDN></device></root>''';

void main() {
  late _FakeSsdp ssdp;
  late Map<String, String> descriptions;
  late Set<String> fetched;
  final duration = const Duration(milliseconds: 120);

  CastDiscovery build() => CastDiscovery(
        ssdp: ssdp,
        scanDuration: duration,
        fetchDescription: (location) async {
          fetched.add(location.toString());
          final body = descriptions[location.toString()];
          if (body == null) throw StateError('not found $location');
          return body;
        },
      );

  setUp(() {
    ssdp = _FakeSsdp();
    descriptions = {};
    fetched = {};
  });

  test('emits a unique MediaRenderer with a resolved control URL', () async {
    const loc = 'http://127.0.0.1:18080/description.xml';
    descriptions[loc] = _description('红果鉴虚拟电视', 'uuid:tv-1');
    final discovery = build();
    addTearDown(discovery.dispose);

    final done = discovery.start();
    ssdp.emit(_reply(loc));
    // Same device answering twice (re-broadcast) must not duplicate it.
    ssdp.emit(_reply(loc));
    await done;

    expect(ssdp.searches, 1);
    expect(discovery.scanning, isFalse);
    expect(discovery.devices, hasLength(1));
    final device = discovery.devices.single;
    expect(device, isA<CastDevice>());
    expect(device.friendlyName, '红果鉴虚拟电视');
    expect(device.udn, 'uuid:tv-1');
    expect(
      device.avTransportControlUrl.toString(),
      'http://127.0.0.1:18080/control/avtransport',
    );
    expect(
      device.renderingControlUrl.toString(),
      'http://127.0.0.1:18080/control/rendering',
    );
    // LOCATION fetched only once despite two announcements.
    expect(fetched, hasLength(1));
  });

  test('ignores non-MediaRenderer devices and unparseable replies', () async {
    const tvLoc = 'http://127.0.0.1:18080/description.xml';
    const nasLoc = 'http://127.0.0.1:9999/d.xml';
    descriptions[tvLoc] = _description('TV', 'uuid:tv');
    descriptions[nasLoc] = _mediaServerXml;
    final discovery = build();
    addTearDown(discovery.dispose);

    final done = discovery.start();
    ssdp.emit(_reply(nasLoc));
    ssdp.emit(_reply(tvLoc));
    ssdp.emit('not an http datagram');
    await done;

    expect(discovery.devices.map((d) => d.udn), ['uuid:tv']);
  });

  test('a failed description fetch does not crash the scan', () async {
    final discovery = build();
    addTearDown(discovery.dispose);
    final done = discovery.start();
    ssdp.emit(_reply('http://127.0.0.1:1/dead.xml'));
    await expectLater(done, completes);
    expect(discovery.devices, isEmpty);
  });

  test('notifies listeners while scanning and when a device appears', () async {
    const loc = 'http://127.0.0.1:18080/description.xml';
    descriptions[loc] = _description('TV', 'uuid:tv');
    final discovery = build();
    addTearDown(discovery.dispose);

    final events = <String>[];
    discovery.addListener(() {
      events.add(discovery.scanning ? 'scanning' : 'idle:${discovery.devices.length}');
    });

    final done = discovery.start();
    expect(discovery.scanning, isTrue);
    ssdp.emit(_reply(loc));
    await done;
    expect(events.first, 'scanning');
    expect(events, contains('idle:1'));
  });

  test('rescan clears stale devices and rediscovers', () async {
    const loc = 'http://127.0.0.1:18080/description.xml';
    descriptions[loc] = _description('TV', 'uuid:tv');
    final discovery = build();
    addTearDown(discovery.dispose);

    final first = discovery.start();
    ssdp.emit(_reply(loc));
    await first;
    expect(discovery.devices, hasLength(1));

    final second = discovery.rescan();
    expect(discovery.devices, isEmpty);
    ssdp.emit(_reply(loc));
    await second;
    expect(discovery.devices, hasLength(1));
    expect(ssdp.searches, 2);
  });

  test('stop abandons late replies so no device is added after stopping', () async {
    const loc = 'http://127.0.0.1:18080/description.xml';
    descriptions[loc] = _description('TV', 'uuid:tv');
    final discovery = build();
    addTearDown(discovery.dispose);

    unawaited(discovery.start());
    await discovery.stop();
    ssdp.emit(_reply(loc));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(discovery.scanning, isFalse);
    expect(discovery.devices, isEmpty);
  });

  test('start while already scanning is a no-op (single search burst)', () async {
    final discovery = build();
    addTearDown(discovery.dispose);
    unawaited(discovery.start());
    unawaited(discovery.start());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ssdp.searches, 1);
    await discovery.stop();
  });

  test('a datagram stream error is swallowed and the scan still finishes',
      () async {
    final discovery = build();
    addTearDown(discovery.dispose);
    ssdp.replyError = StateError('multicast noise');
    final done = discovery.start();
    ssdp.emit('ignored');
    await expectLater(done, completes);
    expect(discovery.devices, isEmpty);
  });

  test('a transport that fails to create leaves discovery idle, not throwing',
      () async {
    final discovery = CastDiscovery(
      scanDuration: duration,
      fetchDescription: (_) async => '',
      transportFactory: (_) async =>
          throw StateError('socket bind denied'),
    );
    addTearDown(discovery.dispose);
    await expectLater(discovery.start(), completes);
    expect(discovery.scanning, isFalse);
    expect(discovery.devices, isEmpty);
  });

  group('SSDP NOTIFY (unsolicited renderer announcements)', () {
    String notifyAlive(String location) => [
          'NOTIFY * HTTP/1.1',
          'HOST: 239.255.255.250:1900',
          'CACHE-CONTROL: max-age=1800',
          'NT: $mediaRendererDeviceType',
          'NTS: ssdp:alive',
          'USN: uuid:tv-notify::$mediaRendererDeviceType',
          'LOCATION: $location',
          '',
          '',
        ].join('\r\n');

    final notifyByeBye = [
      'NOTIFY * HTTP/1.1',
      'HOST: 239.255.255.250:1900',
      'NT: urn:schemas-upnp-org:device:MediaRenderer:1',
      'NTS: ssdp:byebye',
      'USN: uuid:tv-notify::urn:schemas-upnp-org:device:MediaRenderer:1',
      '',
      '',
    ].join('\r\n');

    test('parser accepts NOTIFY and responses but rejects M-SEARCH', () {
      final headers = parseSsdpHeaders(notifyAlive('http://192.168.1.20/d.xml'));
      expect(headers?['nts'], 'ssdp:alive');
      expect(headers?['location'], 'http://192.168.1.20/d.xml');

      final response = parseSsdpHeaders(_reply('http://127.0.0.1/d.xml'));
      expect(response?['location'], 'http://127.0.0.1/d.xml');

      final search = parseSsdpHeaders(buildMSearch(
        host: '239.255.255.250',
        port: 1900,
      ));
      expect(search, isNull);
    });

    test('an ssdp:alive NOTIFY adds the renderer without an M-SEARCH reply',
        () async {
      const loc = 'http://192.168.1.20:52235/description.xml';
      descriptions[loc] = _description('客厅电视', 'uuid:tv-notify');
      final discovery = build();
      addTearDown(discovery.dispose);

      final done = discovery.start();
      ssdp.emit(notifyAlive(loc));
      await done;

      expect(discovery.devices, hasLength(1));
      expect(discovery.devices.single.friendlyName, '客厅电视');
      expect(discovery.devices.single.isLoopback, isFalse);
    });

    test('an ssdp:byebye NOTIFY without LOCATION is ignored safely',
        () async {
      final discovery = build();
      addTearDown(discovery.dispose);

      final done = discovery.start();
      ssdp.emit(notifyByeBye);
      await expectLater(done, completes);
      expect(discovery.scanning, isFalse);
      expect(discovery.devices, isEmpty);
    });

    test('alive NOTIFY and M-SEARCH replies de-duplicate by UDN', () async {
      const loc = 'http://192.168.1.20:52235/description.xml';
      descriptions[loc] = _description('客厅电视', 'uuid:tv-notify');
      final discovery = build();
      addTearDown(discovery.dispose);

      final done = discovery.start();
      ssdp.emit(notifyAlive(loc));
      ssdp.emit(_reply(loc));
      await done;

      expect(discovery.devices, hasLength(1));
      expect(fetched, hasLength(1));
    });
  });

  group('manual renderer resolution', () {
    const lanLocation = 'http://192.168.1.20:9197/description.xml';

    test('resolves a renderer by address without binding an SSDP socket',
        () async {
      var transportCreates = 0;
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (location) async {
          final body = descriptions[location.toString()];
          if (body == null) throw StateError('not found $location');
          return body;
        },
        transportFactory: (_) async {
          transportCreates++;
          return _FakeSsdp();
        },
      );
      addTearDown(discovery.dispose);
      descriptions[lanLocation] = _description('客厅电视', 'uuid:lan');

      final device =
          await discovery.resolveManualRenderer(Uri.parse(lanLocation));

      expect(device, isNotNull);
      expect(device!.friendlyName, '客厅电视');
      expect(device.udn, 'uuid:lan');
      expect(device.isLoopback, isFalse);
      expect(
        device.avTransportControlUrl.toString(),
        'http://192.168.1.20:9197/control/avtransport',
      );
      // No SSDP transport was ever created: manual resolution is HTTP-only.
      expect(transportCreates, 0);
      expect(discovery.scanning, isFalse);
      expect(discovery.devices.single.udn, 'uuid:lan');
    });

    test('resolving the same renderer twice de-duplicates by UDN', () async {
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async =>
            _description('客厅电视', 'uuid:lan'),
      );
      addTearDown(discovery.dispose);

      final first =
          await discovery.resolveManualRenderer(Uri.parse(lanLocation));
      final second =
          await discovery.resolveManualRenderer(Uri.parse(lanLocation));

      expect(first, same(second));
      expect(discovery.devices, hasLength(1));
    });

    test('returns null for a non-MediaRenderer description', () async {
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async => _mediaServerXml,
      );
      addTearDown(discovery.dispose);

      final device =
          await discovery.resolveManualRenderer(Uri.parse(lanLocation));
      expect(device, isNull);
      expect(discovery.devices, isEmpty);
    });

    test('propagates a fetch failure so the caller can surface an error',
        () async {
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async => throw StateError('unreachable'),
      );
      addTearDown(discovery.dispose);

      await expectLater(
        discovery.resolveManualRenderer(Uri.parse(lanLocation)),
        throwsA(isA<StateError>()),
      );
      expect(discovery.devices, isEmpty);
    });
  });

  group('permission-driven discovery mode', () {
    const denied = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.denied,
    );
    const undetermined = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.undetermined,
    );
    const grantedNoEntitlement = CastLanCapabilities(
      multicastEntitlement: false,
      localNetwork: CastLocalNetworkStatus.granted,
    );
    const fullyGranted = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.granted,
    );

    CastDiscovery build(_FakePermission permission) {
      return CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async => '',
        permission: permission,
        isIOS: permission.isIOSValue,
        transportFactory: (mode) async {
          permission.factoryModes.add(mode);
          return _FakeSsdp();
        },
      );
    }

    test('iOS denied local network falls back to loopback with guidance',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: denied,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();

      expect(permission.factoryModes, [CastDiscoveryMode.loopbackOnly]);
      expect(permission.requestCalls, 1);
      expect(
        discovery.guidance,
        CastDiscoveryGuidance.localNetworkDenied,
      );
    });

    test('iOS undetermined local network stays loopback and prompts once',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: undetermined,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();

      expect(permission.factoryModes, [CastDiscoveryMode.loopbackOnly]);
      expect(
        discovery.guidance,
        CastDiscoveryGuidance.localNetworkUndetermined,
      );
    });

    test('iOS granted without multicast entitlement uses unicast sweep',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: grantedNoEntitlement,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();

      // Local Network is granted: unicast subnet sweep works without the
      // Apple-reviewed Multicast Networking entitlement.
      expect(
        permission.factoryModes,
        [CastDiscoveryMode.physicalLanUnicast],
      );
      expect(
        discovery.guidance,
        CastDiscoveryGuidance.multicastEntitlementMissing,
      );
    });

    test('iOS fully granted selects physical LAN discovery', () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: fullyGranted,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();

      expect(permission.factoryModes, [CastDiscoveryMode.physicalLan]);
      expect(permission.requestCalls, 1);
      expect(discovery.guidance, CastDiscoveryGuidance.none);
    });

    test('non-iOS always uses physical LAN without touching the channel',
        () async {
      final permission = _FakePermission(isIOSValue: false);
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();

      expect(permission.factoryModes, [CastDiscoveryMode.physicalLan]);
      expect(permission.capabilitiesCalls, 0);
      expect(permission.requestCalls, 0);
      expect(discovery.guidance, CastDiscoveryGuidance.none);
    });

    test('rescan re-reads capabilities but never re-triggers the prompt',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: fullyGranted,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await discovery.start();
      await discovery.rescan();

      expect(permission.requestCalls, 1);
      expect(permission.capabilitiesCalls, 2);
      expect(
        permission.factoryModes,
        [CastDiscoveryMode.physicalLan, CastDiscoveryMode.physicalLan],
      );
    });

    test('a capabilities failure falls back to loopback and still finishes',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesError: PlatformException(code: 'CAST_LAN_UNAVAILABLE'),
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await expectLater(discovery.start(), completes);
      expect(discovery.scanning, isFalse);
      expect(permission.factoryModes, [CastDiscoveryMode.loopbackOnly]);
      expect(discovery.guidance, CastDiscoveryGuidance.none);
    });

    test('a prompt delivery failure is swallowed and capabilities still gate',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        requestError: PlatformException(code: 'PROMPT_FAILED'),
        capabilitiesResult: fullyGranted,
      );
      final discovery = build(permission);
      addTearDown(discovery.dispose);

      await expectLater(discovery.start(), completes);
      expect(permission.factoryModes, [CastDiscoveryMode.physicalLan]);
      expect(permission.requestCalls, 1);
    });

    test('dispose during transport creation disposes the late transport',
        () async {
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: fullyGranted,
      );
      final created = Completer<_FakeSsdp>();
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async => '',
        permission: permission,
        isIOS: true,
        transportFactory: (_) => created.future,
      );

      unawaited(discovery.start());
      // Let the scan reach the transport factory (mode resolution is sync in
      // the fake) and park on the pending future.
      await Future<void>.delayed(Duration.zero);
      discovery.dispose();
      final ssdp = _FakeSsdp();
      created.complete(ssdp);
      await Future<void>.delayed(Duration.zero);

      expect(ssdp.disposed, isTrue);
    });

    test(
        'the default transport factory creates a real loopback transport when '
        'the permission gates deny physical discovery', () async {
      // Covers the production IoCastSsdpTransport.create seam: denied gates
      // resolve to loopback-only, so the real socket binds 127.0.0.1 without
      // a multicast join or a subnet sweep (hermetic on the host).
      final permission = _FakePermission(
        isIOSValue: true,
        capabilitiesResult: const CastLanCapabilities(
          multicastEntitlement: false,
          localNetwork: CastLocalNetworkStatus.denied,
        ),
      );
      final discovery = CastDiscovery(
        scanDuration: duration,
        fetchDescription: (_) async => '',
        permission: permission,
        isIOS: true,
      );
      addTearDown(discovery.dispose);

      await expectLater(discovery.start(), completes);
      expect(discovery.scanning, isFalse);
      expect(discovery.devices, isEmpty);
    });
  });
}
