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
