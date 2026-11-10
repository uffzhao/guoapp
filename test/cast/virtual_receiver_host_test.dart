import 'package:duanju_app/cast/virtual_receiver_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel(castReceiverMethodChannel);
  const eventChannel = EventChannel(castReceiverEventChannel);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late MockStreamHandlerEventSink eventSink;
  bool listenCanceled = false;

  void setMethodHandler(Object? Function(MethodCall call)? handler) {
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      return handler?.call(call);
    });
  }

  void mockStatusStream() {
    listenCanceled = false;
    messenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (arguments, events) {
          eventSink = events;
        },
        onCancel: (_) => listenCanceled = true,
      ),
    );
  }

  setUp(() {
    calls = <MethodCall>[];
    listenCanceled = false;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methodChannel, null);
    messenger.setMockStreamHandler(eventChannel, null);
  });

  group('method channel', () {
    test('start invokes start and resolves true', () async {
      setMethodHandler((call) {
        expect(call.method, 'start');
        return true;
      });
      final host = VirtualReceiverHost();

      await expectLater(host.start(), completion(isTrue));
      expect(calls.map((c) => c.method), ['start']);
    });

    test('start maps a null native reply to false', () async {
      setMethodHandler((_) => null);
      await expectLater(VirtualReceiverHost().start(), completion(isFalse));
    });

    test('start surfaces native errors', () async {
      setMethodHandler(
        (_) => throw PlatformException(code: 'CAST_START_FAILED'),
      );
      await expectLater(
        VirtualReceiverHost().start(),
        throwsA(isA<PlatformException>()),
      );
    });

    test('stop invokes stop', () async {
      setMethodHandler((_) => true);
      await VirtualReceiverHost().stop();
      expect(calls.single.method, 'stop');
    });

    test('isRunning returns the native flag', () async {
      setMethodHandler((_) => true);
      await expectLater(VirtualReceiverHost().isRunning(), completion(isTrue));

      setMethodHandler((_) => false);
      await expectLater(VirtualReceiverHost().isRunning(), completion(isFalse));

      setMethodHandler((_) => null);
      await expectLater(VirtualReceiverHost().isRunning(), completion(isFalse));
    });

    test('unknown methods throw MissingPluginException', () async {
      setMethodHandler((_) => throw MissingPluginException());
      await expectLater(
        VirtualReceiverHost().isRunning(),
        throwsA(isA<MissingPluginException>()),
      );
    });

    test('playbackHealth decodes the full engine + layer payload', () async {
      setMethodHandler((call) {
        expect(call.method, 'playbackHealth');
        return <String, Object?>{
          'running': true,
          'engineMounted': true,
          'hasCurrentItem': true,
          'itemStatus': 'readyToPlay',
          'timeControlStatus': 'playing',
          'viewCount': 2,
          'readyForDisplayCount': 1,
          'layerWidth': 384,
          'layerHeight': 216,
          'position': 12,
          'duration': 120,
        };
      });
      final health = await VirtualReceiverHost().playbackHealth();

      expect(health.running, isTrue);
      expect(health.engineMounted, isTrue);
      expect(health.hasCurrentItem, isTrue);
      expect(health.itemStatus, 'readyToPlay');
      expect(health.timeControlStatus, 'playing');
      expect(health.viewCount, 2);
      expect(health.readyForDisplayCount, 1);
      expect(health.layerWidth, 384);
      expect(health.layerHeight, 216);
      expect(health.position, 12);
      expect(health.duration, 120);
      expect(health.layerReady, isTrue);
      expect(health.hasLayerSize, isTrue);
      expect(health.toString(), contains('readyToPlay'));
    });

    test('playbackHealth falls back to safe defaults on a partial payload',
        () async {
      setMethodHandler((_) => <String, Object?>{});
      final health = await VirtualReceiverHost().playbackHealth();

      expect(health.running, isFalse);
      expect(health.engineMounted, isFalse);
      expect(health.hasCurrentItem, isFalse);
      expect(health.itemStatus, 'none');
      expect(health.timeControlStatus, 'paused');
      expect(health.viewCount, 0);
      expect(health.readyForDisplayCount, 0);
      expect(health.layerWidth, 0);
      expect(health.layerHeight, 0);
      expect(health.position, 0);
      expect(health.duration, 0);
      expect(health.layerReady, isFalse);
      expect(health.hasLayerSize, isFalse);
    });

    test('playbackHealth surfaces native errors', () async {
      setMethodHandler(
        (_) => throw PlatformException(code: 'HEALTH_FAILED'),
      );
      await expectLater(
        VirtualReceiverHost().playbackHealth(),
        throwsA(isA<PlatformException>()),
      );
    });

    test('rebindViews invokes the rebind channel method', () async {
      setMethodHandler((call) {
        expect(call.method, 'rebindViews');
        return true;
      });
      await VirtualReceiverHost().rebindViews();
      expect(calls.single.method, 'rebindViews');
    });
  });

  group('status stream', () {
    test('decodes a running PLAYING snapshot with media url', () async {
      mockStatusStream();
      final host = VirtualReceiverHost();

      final first = host.status.first;
      await pumpEventQueue();
      eventSink.success(<String, Object?>{
        'running': true,
        'state': 'PLAYING',
        'position': 12.5,
        'duration': 600,
        'volume': 42,
        'muted': false,
        'mediaUrl': 'http://127.0.0.1:9/t/ep.mp4',
      });

      final status = await first;
      expect(status.running, isTrue);
      expect(status.state, castStatePlaying);
      expect(status.isPlaying, isTrue);
      expect(status.position, 12.5);
      expect(status.duration, 600);
      expect(status.volume, 42);
      expect(status.muted, isFalse);
      expect(status.hasMedia, isTrue);
      expect(status.mediaUrl, 'http://127.0.0.1:9/t/ep.mp4');
      expect(status.toString(), contains('PLAYING'));
    });

    test('decodes a stopped snapshot with absent fields and null media',
        () async {
      mockStatusStream();
      final host = VirtualReceiverHost();

      final first = host.status.first;
      await pumpEventQueue();
      eventSink.success(<String, Object?>{'running': false});

      final status = await first;
      expect(status.running, isFalse);
      expect(status.state, castStateNoMedia);
      expect(status.position, 0);
      expect(status.duration, 0);
      expect(status.volume, 0);
      expect(status.muted, isFalse);
      expect(status.hasMedia, isFalse);
      expect(status.isPlaying, isFalse);
    });

    test('propagates native error events', () async {
      mockStatusStream();
      final host = VirtualReceiverHost();

      final future = host.status.first;
      await pumpEventQueue();
      eventSink.error(code: 'CAST_BROKEN', message: 'boom');

      await expectLater(
        future,
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'CAST_BROKEN')
              .having((e) => e.message, 'message', 'boom'),
        ),
      );
    });

    test('supports multiple listeners and cancels the native stream', () async {
      mockStatusStream();
      final host = VirtualReceiverHost();

      final s1 = host.status.listen((_) {});
      final s2 = host.status.listen((_) {});
      await pumpEventQueue();
      expect(listenCanceled, isFalse);

      await s1.cancel();
      await s2.cancel();
      await pumpEventQueue();
      expect(listenCanceled, isTrue);
    });

    test('reuses one broadcast stream across getters', () async {
      mockStatusStream();
      final host = VirtualReceiverHost();
      expect(identical(host.status, host.status), isTrue);
    });
  });
}
