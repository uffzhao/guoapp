import 'package:duanju_app/app_device.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('duanju/device');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mockDevice(Future<Object?>? Function(MethodCall call)? handler) {
    messenger.setMockMethodCallHandler(channel, handler);
  }

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'android emulator report parses emulator flag without affecting tv',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      mockDevice((call) async {
        expect(call.method, 'deviceInfo');
        return <String, Object?>{
          'television': false,
          'emulator': true,
          'version': '1.2.3',
        };
      });

      final device = await AppDevice.detect();

      expect(device.emulator, isTrue);
      expect(device.television, isFalse);
      expect(device.version, '1.2.3');
    },
  );

  test('android physical phone report keeps emulator false', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockDevice(
      (_) async => <String, Object?>{
        'television': true,
        'emulator': false,
        'version': '1.0.0',
      },
    );

    final device = await AppDevice.detect();

    expect(device.emulator, isFalse);
    expect(device.television, isTrue);
  });

  test(
    'missing or non-boolean emulator value is treated as physical device',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      for (final emulatorValue in [null, 'true', 1]) {
        mockDevice(
          (_) async => <String, Object?>{
            'television': false,
            'emulator': ?emulatorValue,
          },
        );

        final device = await AppDevice.detect();

        expect(device.emulator, isFalse, reason: 'value=$emulatorValue');
      }
    },
  );

  test('invalid television payload returns fallback unchanged', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const fallback = AppDevice(television: true, version: 'fallback');
    mockDevice((_) async => <String, Object?>{'version': '1.2.3'});

    final device = await AppDevice.detect(fallback: fallback);

    expect(device.emulator, isFalse);
    expect(device.television, isTrue);
    expect(device.version, 'fallback');
  });

  test('channel errors fall back to a physical device', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockDevice((_) async => throw PlatformException(code: 'unavailable'));
    expect((await AppDevice.detect()).emulator, isFalse);

    mockDevice((_) async => throw MissingPluginException());
    expect((await AppDevice.detect()).emulator, isFalse);
  });

  test('slow native reply falls back instead of hanging startup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockDevice(
      (_) async => Future<Object?>.delayed(
        const Duration(seconds: 3),
      ).then((_) => <String, Object?>{'television': false, 'emulator': true}),
    );

    final device = await AppDevice.detect();

    expect(device.emulator, isFalse);
  });

  test(
    'non-android platforms never query the device channel and report false',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      mockDevice(
        (_) async =>
            throw TestFailure('deviceInfo must not be called off Android'),
      );

      final device = await AppDevice.detect();

      expect(device.emulator, isFalse);
    },
  );
}
