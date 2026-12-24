import 'package:duanju_app/cast/virtual_receiver_host.dart';
import 'package:duanju_app/diary_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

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

    test('playUrl sends the url once over the receiver channel', () async {
      const mediaUrl = 'https://example.com/clips/a.mp4';
      setMethodHandler((call) {
        expect(call.method, 'playUrl');
        expect(call.arguments, <String, Object?>{'url': mediaUrl});
        return true;
      });

      await expectLater(
        VirtualReceiverHost().playUrl(mediaUrl),
        completes,
      );
      expect(calls, hasLength(1));
      expect(calls.single.method, 'playUrl');
      expect(calls.single.arguments, <String, Object?>{'url': mediaUrl});
    });

    test('playUrl surfaces PlatformException from the native side', () async {
      setMethodHandler(
        (_) => throw PlatformException(code: 'CAST_INVALID_URL'),
      );
      await expectLater(
        VirtualReceiverHost().playUrl('https://example.com/a.mp4'),
        throwsA(isA<PlatformException>()),
      );
    });

    test('playUrl surfaces MissingPluginException without swallowing it',
        () async {
      setMethodHandler((_) => throw MissingPluginException());
      await expectLater(
        VirtualReceiverHost().playUrl('https://example.com/a.mp4'),
        throwsA(isA<MissingPluginException>()),
      );
    });
  });

  group('transport controls', () {
    test('pause sends transportPause without arguments', () async {
      setMethodHandler((call) {
        expect(call.method, 'transportPause');
        expect(call.arguments, isNull);
        return true;
      });

      await VirtualReceiverHost().pausePlayback();

      expect(calls.single.method, 'transportPause');
      expect(calls.single.arguments, isNull);
    });

    test('resume sends transportResume without arguments', () async {
      setMethodHandler((call) {
        expect(call.method, 'transportResume');
        return true;
      });

      await VirtualReceiverHost().resumePlayback();

      expect(calls.single.method, 'transportResume');
    });

    test('stop sends transportStop without arguments', () async {
      setMethodHandler((call) {
        expect(call.method, 'transportStop');
        return true;
      });

      await VirtualReceiverHost().stopPlayback();

      expect(calls.single.method, 'transportStop');
    });

    test('seek sends the exact seconds as a double', () async {
      setMethodHandler((call) {
        expect(call.method, 'transportSeek');
        expect(call.arguments, <String, Object?>{'seconds': 78.5});
        return true;
      });

      await VirtualReceiverHost().seekPlayback(78.5);

      expect(calls.single.method, 'transportSeek');
      expect(calls.single.arguments, <String, Object?>{'seconds': 78.5});
    });

    test('setVolume sends the exact 0..100 int', () async {
      setMethodHandler((call) {
        expect(call.method, 'transportSetVolume');
        expect(call.arguments, <String, Object?>{'volume': 42});
        return true;
      });

      await VirtualReceiverHost().setPlaybackVolume(42);

      expect(calls.single.method, 'transportSetVolume');
      expect(calls.single.arguments, <String, Object?>{'volume': 42});
    });

    test('transport failures surface PlatformException unchanged', () async {
      setMethodHandler(
        (_) => throw PlatformException(code: 'CAST_RECEIVER_NOT_RUNNING'),
      );

      await expectLater(
        VirtualReceiverHost().pausePlayback(),
        throwsA(isA<PlatformException>()),
      );
    });

    test('transport failures surface MissingPluginException unchanged',
        () async {
      setMethodHandler((_) => throw MissingPluginException());

      await expectLater(
        VirtualReceiverHost().seekPlayback(10),
        throwsA(isA<MissingPluginException>()),
      );
    });
  });

  group('media analysis', () {
    const fullPayload = <String, Object?>{
      'videoCodec': 'hvc1',
      'videoCodecName': 'H.265/HEVC',
      'profile': 'Main',
      'level': '4.0',
      'width': 1920,
      'height': 1080,
      'frameRate': 25.0,
      'bitRate': 1500000.0,
      'durationSeconds': 135.5,
      'audioCodec': 'mp4a',
      'audioCodecName': 'AAC',
      'audioSampleRate': 44100.0,
      'audioChannels': 2,
    };

    test('analyzeMedia sends the url and decodes every field', () async {
      const mediaUrl = 'https://example.com/clips/episode.mp4';
      setMethodHandler((call) {
        expect(call.method, 'analyzeMedia');
        expect(call.arguments, <String, Object?>{'url': mediaUrl});
        return fullPayload;
      });

      final info = await VirtualReceiverHost().analyzeMedia(mediaUrl);

      expect(calls.single.method, 'analyzeMedia');
      expect(info.videoCodec, 'hvc1');
      expect(info.videoCodecName, 'H.265/HEVC');
      expect(info.profile, 'Main');
      expect(info.level, '4.0');
      expect(info.width, 1920);
      expect(info.height, 1080);
      expect(info.frameRate, 25.0);
      expect(info.bitRate, 1500000.0);
      expect(info.durationSeconds, 135.5);
      expect(info.audioCodec, 'mp4a');
      expect(info.audioCodecName, 'AAC');
      expect(info.audioSampleRate, 44100.0);
      expect(info.audioChannels, 2);
      expect(info.hasVideo, isTrue);
      expect(info.hasAudio, isTrue);
      expect(info.toString(), contains('H.265/HEVC'));
    });

    test('analyzeMedia falls back to safe defaults on a partial payload',
        () async {
      setMethodHandler((_) => <String, Object?>{});

      final info = await VirtualReceiverHost()
          .analyzeMedia('https://example.com/clip.mp4');

      expect(info.videoCodec, '');
      expect(info.videoCodecName, '');
      expect(info.profile, '');
      expect(info.level, '');
      expect(info.width, 0);
      expect(info.height, 0);
      expect(info.frameRate, 0);
      expect(info.bitRate, 0);
      expect(info.durationSeconds, 0);
      expect(info.audioCodec, '');
      expect(info.audioCodecName, '');
      expect(info.audioSampleRate, 0);
      expect(info.audioChannels, 0);
      expect(info.hasVideo, isFalse);
      expect(info.hasAudio, isFalse);
    });

    test('analyzeMedia accepts numeric fields sent as ints', () async {
      setMethodHandler(
        (_) => <String, Object?>{
          'frameRate': 30,
          'bitRate': 2400000,
          'audioSampleRate': 48000,
        },
      );

      final info = await VirtualReceiverHost()
          .analyzeMedia('https://example.com/clip.mp4');

      expect(info.frameRate, 30.0);
      expect(info.bitRate, 2400000.0);
      expect(info.audioSampleRate, 48000.0);
    });

    test('analyzeMedia surfaces native failures unchanged', () async {
      setMethodHandler(
        (_) => throw PlatformException(code: 'CAST_MEDIA_ANALYZE_FAILED'),
      );

      await expectLater(
        VirtualReceiverHost()
            .analyzeMedia('https://example.com/clip.mp4'),
        throwsA(isA<PlatformException>()),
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

  group('bootVirtualReceiverIfEnabled', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(methodChannel, null);
    });

    test('flag on checks isRunning then starts exactly once', () async {
      final store = await openStore({'castVirtualReceiver': true});
      setMethodHandler((call) {
        if (call.method == 'isRunning') return false;
        if (call.method == 'start') return true;
        return null;
      });

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
      );

      expect(calls.map((c) => c.method), ['isRunning', 'start']);
    });

    test('flag off never touches the receiver channel', () async {
      final store = await openStore(const {});
      setMethodHandler((_) => throw StateError('should not be called'));

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
      );

      expect(calls, isEmpty);
    });

    test('non-iOS platform never touches the receiver channel', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final store = await openStore({'castVirtualReceiver': true});
      setMethodHandler((_) => throw StateError('should not be called'));

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
      );

      expect(calls, isEmpty);
    });

    test('start returning false is logged and does not throw', () async {
      final store = await openStore({'castVirtualReceiver': true});
      final logs = <String>[];
      setMethodHandler((call) {
        if (call.method == 'isRunning') return false;
        if (call.method == 'start') return false;
        return null;
      });

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
        log: logs.add,
      );

      expect(calls.map((c) => c.method), ['isRunning', 'start']);
      expect(logs, hasLength(1));
      expect(logs.single, contains('失败'));
    });

    test('start throwing is logged and does not throw', () async {
      final store = await openStore({'castVirtualReceiver': true});
      final logs = <String>[];
      setMethodHandler((call) {
        if (call.method == 'isRunning') return false;
        if (call.method == 'start') throw PlatformException(code: 'X');
        return null;
      });

      await expectLater(
        bootVirtualReceiverIfEnabled(
          store: store,
          host: VirtualReceiverHost(),
          log: logs.add,
        ),
        completes,
      );
      expect(logs, hasLength(1));
      expect(logs.single, contains('异常'));
    });

    test('already-running receiver skips start (idempotent)', () async {
      final store = await openStore({'castVirtualReceiver': true});
      setMethodHandler((call) {
        if (call.method == 'isRunning') return true;
        if (call.method == 'start') {
          throw StateError('start must not be called when already running');
        }
        return null;
      });

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
      );

      expect(calls.map((c) => c.method), ['isRunning']);
    });

    test('repeated calls while running never issue a second start', () async {
      final store = await openStore({'castVirtualReceiver': true});
      var running = false;
      setMethodHandler((call) {
        if (call.method == 'isRunning') return running;
        if (call.method == 'start') {
          running = true;
          return true;
        }
        return null;
      });
      final host = VirtualReceiverHost();

      await bootVirtualReceiverIfEnabled(store: store, host: host);
      await bootVirtualReceiverIfEnabled(store: store, host: host);

      final starts = calls.where((c) => c.method == 'start').length;
      expect(starts, 1);
    });

    test('defaults to DiaryService logging when no log callback supplied',
        () async {
      final store = await openStore({'castVirtualReceiver': true});
      setMethodHandler((call) {
        if (call.method == 'isRunning') return false;
        if (call.method == 'start') return true;
        return null;
      });

      await bootVirtualReceiverIfEnabled(
        store: store,
        host: VirtualReceiverHost(),
      );

      expect(
        DiaryService.entries.any((e) => e.contains('冷启动成功')),
        isTrue,
      );
    });
  });
}
