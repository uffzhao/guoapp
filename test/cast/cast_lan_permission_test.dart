import 'package:duanju_app/cast/cast_lan_permission.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(castLanPermissionChannel);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;

  void setHandler(Object? Function(MethodCall call)? handler) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler?.call(call);
    });
  }

  setUp(() {
    calls = <MethodCall>[];
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  group('wire mapping', () {
    test('decodes every entitlement x local-network combination', () {
      final cases = <Map<String, Object?>, CastLanCapabilities>{
        {
          'multicastEntitlement': true,
          'localNetwork': 'granted',
        }: const CastLanCapabilities(
          multicastEntitlement: true,
          localNetwork: CastLocalNetworkStatus.granted,
        ),
        {
          'multicastEntitlement': true,
          'localNetwork': 'denied',
        }: const CastLanCapabilities(
          multicastEntitlement: true,
          localNetwork: CastLocalNetworkStatus.denied,
        ),
        {
          'multicastEntitlement': true,
          'localNetwork': 'undetermined',
        }: const CastLanCapabilities(
          multicastEntitlement: true,
          localNetwork: CastLocalNetworkStatus.undetermined,
        ),
        {
          'multicastEntitlement': false,
          'localNetwork': 'granted',
        }: const CastLanCapabilities(
          multicastEntitlement: false,
          localNetwork: CastLocalNetworkStatus.granted,
        ),
      };
      for (final entry in cases.entries) {
        final decoded = CastLanCapabilities.fromJson(entry.key);
        expect(decoded, entry.value);
        expect(decoded.toString(), contains('localNetwork'));
      }
    });

    test('unknown and missing wire values fall back to safe defaults', () {
      final unknown = CastLanCapabilities.fromJson(const {
        'multicastEntitlement': true,
        'localNetwork': 'weird',
      });
      expect(unknown.localNetwork, CastLocalNetworkStatus.undetermined);

      final missing = CastLanCapabilities.fromJson(const {});
      expect(missing.multicastEntitlement, isFalse);
      expect(missing.localNetwork, CastLocalNetworkStatus.undetermined);
      expect(missing.physicalMulticastAllowed, isFalse);
    });

    test('physical multicast requires both gates to pass', () {
      const granted = CastLanCapabilities(
        multicastEntitlement: true,
        localNetwork: CastLocalNetworkStatus.granted,
      );
      expect(granted.physicalMulticastAllowed, isTrue);

      for (final blocked in const [
        CastLanCapabilities(
          multicastEntitlement: false,
          localNetwork: CastLocalNetworkStatus.granted,
        ),
        CastLanCapabilities(
          multicastEntitlement: true,
          localNetwork: CastLocalNetworkStatus.denied,
        ),
        CastLanCapabilities(
          multicastEntitlement: true,
          localNetwork: CastLocalNetworkStatus.undetermined,
        ),
      ]) {
        expect(blocked.physicalMulticastAllowed, isFalse);
      }
    });

    test('equal snapshots share hash codes and deduplicate in sets', () {
      const a = CastLanCapabilities(
        multicastEntitlement: true,
        localNetwork: CastLocalNetworkStatus.denied,
      );
      const b = CastLanCapabilities(
        multicastEntitlement: true,
        localNetwork: CastLocalNetworkStatus.denied,
      );
      expect(a.hashCode, b.hashCode);
      final deduplicated = <CastLanCapabilities>{};
      deduplicated
        ..add(a)
        ..add(b);
      expect(deduplicated, hasLength(1));
    });
  });

  group('android (non-iOS) platform', () {
    test(
      'capabilities always reports entitled and granted without a call',
      () async {
        setHandler((_) => fail('Android must never touch the iOS channel'));
        final permission = CastLanPermission(isIOS: false);

        final capabilities = await permission.capabilities();

        expect(capabilities.multicastEntitlement, isTrue);
        expect(capabilities.localNetwork, CastLocalNetworkStatus.granted);
        expect(capabilities.physicalMulticastAllowed, isTrue);
        expect(calls, isEmpty);
      },
    );

    test('requestLocalNetwork returns granted without a call', () async {
      setHandler((_) => fail('Android must never touch the iOS channel'));
      final permission = CastLanPermission(isIOS: false);

      final status = await permission.requestLocalNetwork();

      expect(status, CastLocalNetworkStatus.granted);
      expect(calls, isEmpty);
    });
  });

  group('iOS platform', () {
    test('capabilities decodes the native payload', () async {
      setHandler((call) {
        expect(call.method, 'capabilities');
        return <String, Object?>{
          'multicastEntitlement': true,
          'localNetwork': 'granted',
        };
      });
      final permission = CastLanPermission(isIOS: true);

      final capabilities = await permission.capabilities();

      expect(capabilities.multicastEntitlement, isTrue);
      expect(capabilities.localNetwork, CastLocalNetworkStatus.granted);
      expect(calls.single.method, 'capabilities');
    });

    test('null or partial native replies fall back to safe defaults', () async {
      setHandler((_) => null);
      final permission = CastLanPermission(isIOS: true);
      final empty = await permission.capabilities();
      expect(empty.multicastEntitlement, isFalse);
      expect(empty.localNetwork, CastLocalNetworkStatus.undetermined);

      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return <String, Object?>{'localNetwork': 'denied'};
      });
      final partial = await permission.capabilities();
      expect(partial.multicastEntitlement, isFalse);
      expect(partial.localNetwork, CastLocalNetworkStatus.denied);
    });

    test('requestLocalNetwork maps every native status wire value', () async {
      const wireValues = {
        'granted': CastLocalNetworkStatus.granted,
        'denied': CastLocalNetworkStatus.denied,
        'undetermined': CastLocalNetworkStatus.undetermined,
        'unexpected': CastLocalNetworkStatus.undetermined,
        null: CastLocalNetworkStatus.undetermined,
      };
      final permission = CastLanPermission(isIOS: true);
      for (final entry in wireValues.entries) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return entry.key;
        });
        final status = await permission.requestLocalNetwork();
        expect(status, entry.value);
      }
      expect(calls.map((c) => c.method), everyElement('requestLocalNetwork'));
    });

    test('native errors propagate to the caller', () async {
      setHandler((_) => throw PlatformException(code: 'CAST_LAN_BOOM'));
      final permission = CastLanPermission(isIOS: true);
      await expectLater(
        permission.capabilities(),
        throwsA(isA<PlatformException>()),
      );
    });
  });

  group('discovery empty-state guidance', () {
    const granted = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.granted,
    );
    const denied = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.denied,
    );
    const undetermined = CastLanCapabilities(
      multicastEntitlement: true,
      localNetwork: CastLocalNetworkStatus.undetermined,
    );
    const noEntitlement = CastLanCapabilities(
      multicastEntitlement: false,
      localNetwork: CastLocalNetworkStatus.granted,
    );

    test('non-iOS never shows permission guidance', () {
      expect(
        castDiscoveryGuidance(isIOS: false, capabilities: denied),
        CastDiscoveryGuidance.none,
      );
      expect(
        castDiscoveryGuidance(isIOS: false, capabilities: null),
        CastDiscoveryGuidance.none,
      );
    });

    test('iOS denied points the user at system settings', () {
      expect(
        castDiscoveryGuidance(isIOS: true, capabilities: denied),
        CastDiscoveryGuidance.localNetworkDenied,
      );
    });

    test('iOS undetermined asks for the privacy grant', () {
      expect(
        castDiscoveryGuidance(isIOS: true, capabilities: undetermined),
        CastDiscoveryGuidance.localNetworkUndetermined,
      );
    });

    test('iOS granted without entitlement suggests manual address entry', () {
      expect(
        castDiscoveryGuidance(isIOS: true, capabilities: noEntitlement),
        CastDiscoveryGuidance.multicastEntitlementMissing,
      );
    });

    test('iOS fully granted or a missing snapshot uses the generic copy', () {
      expect(
        castDiscoveryGuidance(isIOS: true, capabilities: granted),
        CastDiscoveryGuidance.none,
      );
      expect(
        castDiscoveryGuidance(isIOS: true, capabilities: null),
        CastDiscoveryGuidance.none,
      );
    });
  });

  group('default construction', () {
    test(
      'uses the host platform flag (macOS host behaves as non-iOS)',
      () async {
        setHandler((_) => fail('host test platform must not call the channel'));
        final permission = CastLanPermission();

        final capabilities = await permission.capabilities();

        expect(capabilities.physicalMulticastAllowed, isTrue);
        expect(calls, isEmpty);
      },
    );
  });
}
