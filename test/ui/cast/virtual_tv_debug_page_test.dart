import 'dart:async';

import 'package:duanju_app/cast/cast_lan_exit.dart';
import 'package:duanju_app/cast/cast_playback_context.dart';
import 'package:duanju_app/cast/virtual_receiver_host.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/cast/virtual_tv_debug_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fakes.dart';

const _viewKey = ValueKey<String>('virtual-tv-platform-view');

/// Deterministic stand-in for the channel-backed host. The real method/event
/// channel wiring is covered in virtual_receiver_host_test.dart.
class _FakeHost implements VirtualReceiverHost {
  _FakeHost({
    this.running = false,
    this.startError,
    this.startGate,
    this.startResult = true,
    this.playbackHealthError,
  });

  bool running;
  final Object? startError;
  final Completer<bool>? startGate;
  final bool startResult;

  /// Seam: tests can override the health snapshot returned by playbackHealth.
  CastPlaybackHealth playbackHealthResult = const CastPlaybackHealth(
    running: true,
    engineMounted: true,
    hasCurrentItem: true,
    itemStatus: 'readyToPlay',
    timeControlStatus: 'playing',
    viewCount: 1,
    readyForDisplayCount: 1,
    layerWidth: 100,
    layerHeight: 56,
    position: 12,
    duration: 120,
  );
  final Object? playbackHealthError;
  Object? rebindError;
  Object? playUrlError;
  Completer<void>? playUrlGate;
  void Function(String url)? onPlayUrl;
  final calls = <String>[];
  int playbackCalls = 0;
  int rebindCalls = 0;
  int playUrlCalls = 0;
  final List<String> playUrlArguments = <String>[];

  // Transport card seams (Task 27).
  Object? transportError;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;
  final List<double> seekCalls = <double>[];
  final List<int> volumeCalls = <int>[];

  // Media analysis card seams (Task 27).
  Object? analyzeError;
  int analyzeCalls = 0;
  final List<String> analyzeArguments = <String>[];
  CastMediaProbeInfo analyzeResult = const CastMediaProbeInfo(
    videoCodec: 'hvc1',
    videoCodecName: 'H.265/HEVC',
    profile: 'Main',
    level: '4.0',
    width: 1920,
    height: 1080,
    frameRate: 29.97,
    bitRate: 1500000,
    durationSeconds: 135.5,
    audioCodec: 'mp4a',
    audioCodecName: 'AAC',
    audioSampleRate: 44100,
    audioChannels: 2,
  );
  var streamCanceled = false;
  late final StreamController<VirtualReceiverStatus> controller =
      StreamController<VirtualReceiverStatus>.broadcast(
        onCancel: () => streamCanceled = true,
      );

  @override
  Stream<VirtualReceiverStatus> get status => controller.stream;

  @override
  Future<bool> start() async {
    calls.add('start');
    if (startGate != null) return startGate!.future;
    if (startError != null) throw startError!;
    running = startResult;
    return startResult;
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    running = false;
  }

  @override
  Future<bool> isRunning() async {
    calls.add('isRunning');
    return running;
  }

  @override
  Future<CastPlaybackHealth> playbackHealth() async {
    playbackCalls++;
    final error = playbackHealthError;
    if (error != null) throw error;
    return playbackHealthResult;
  }

  @override
  Future<void> rebindViews() async {
    rebindCalls++;
    final error = rebindError;
    if (error != null) throw error;
  }

  @override
  Future<void> playUrl(String url) async {
    playUrlCalls++;
    playUrlArguments.add(url);
    onPlayUrl?.call(url);
    final gate = playUrlGate;
    if (gate != null) await gate.future;
    final error = playUrlError;
    if (error != null) throw error;
  }

  @override
  Future<void> pausePlayback() async {
    pauseCalls++;
    final error = transportError;
    if (error != null) throw error;
  }

  @override
  Future<void> resumePlayback() async {
    resumeCalls++;
    final error = transportError;
    if (error != null) throw error;
  }

  @override
  Future<void> stopPlayback() async {
    stopCalls++;
    final error = transportError;
    if (error != null) throw error;
  }

  @override
  Future<void> seekPlayback(double seconds) async {
    seekCalls.add(seconds);
    final error = transportError;
    if (error != null) throw error;
  }

  @override
  Future<void> setPlaybackVolume(int volume) async {
    volumeCalls.add(volume);
    final error = transportError;
    if (error != null) throw error;
  }

  @override
  Future<CastMediaProbeInfo> analyzeMedia(String url) async {
    analyzeCalls++;
    analyzeArguments.add(url);
    final error = analyzeError;
    if (error != null) throw error;
    return analyzeResult;
  }

  void emit(VirtualReceiverStatus status) => controller.add(status);

  void emitError(Object error) => controller.addError(error);
}

class _LanRepository extends FakeRepository {
  Object? startError;
  Object? stopError;
  int starts = 0;
  int stops = 0;

  @override
  Future<CastLanEndpoint> castLanStart() async {
    if (startError != null) throw startError!;
    starts++;
    return const CastLanEndpoint(
      port: 53120,
      addresses: ['192.168.1.5'],
      url: 'http://192.168.1.5:53120',
    );
  }

  @override
  Future<void> castLanStop() async {
    if (stopError != null) throw stopError!;
    stops++;
  }
}

/// Records resolve/release traffic for the standalone replay flow. Plans are
/// cast-owned plaintext MP4 by default; [encrypted]/[emptyUrl] model the two
/// unsupported-plan rejections, [resolveError] the bridge failure path.
class _ReplayRepository extends FakeRepository {
  final List<String> releases = <String>[];
  final List<({String drama, String episode})> resolveCalls = [];

  /// Ordered cross-component event log; tests wire [_FakeHost.onPlayUrl] into
  /// [log] so release-before-play ordering is assertable.
  final List<String> log = <String>[];
  Object? resolveError;
  bool encrypted = false;
  bool emptyUrl = false;
  bool releaseThrows = false;
  int _plans = 0;

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    resolveCalls.add((drama: drama.id, episode: episode.id));
    final error = resolveError;
    if (error != null) throw error;
    _plans++;
    log.add('resolve:$_plans');
    return PlaybackPlan(
      url: emptyUrl ? '' : 'http://127.0.0.1:9/replay-$_plans.mp4',
      session: 'replay-session-$_plans',
      decryptionKey: encrypted ? 'secret-key' : '',
    );
  }

  @override
  Future<void> release(String session) async {
    log.add('release:$session');
    releases.add(session);
    if (releaseThrows) throw AppFailure('release failed');
  }
}

VirtualReceiverStatus _status({
  bool running = true,
  String state = castStatePlaying,
  double position = 0,
  double duration = 0,
  int volume = 0,
  bool muted = false,
  String? mediaUrl,
}) => VirtualReceiverStatus(
  running: running,
  state: state,
  position: position,
  duration: duration,
  volume: volume,
  muted: muted,
  mediaUrl: mediaUrl,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeHost hostApi;

  Widget boil(
    LocalStore store,
    _FakeHost host, {
    VirtualTvViewBuilder? view,
    AppRepository? repository,
  }) => MaterialApp(
    home: Scaffold(
      body: AppScope(
        repository: repository ?? FakeRepository(),
        child: VirtualTvDebugPage(store: store, host: host, viewBuilder: view),
      ),
    ),
  );

  setUp(() => hostApi = _FakeHost());

  // The health/LAN/transport/analysis cards sit below the 16:9 surface and
  // status card; give the lazy ListView a tall viewport so every child is
  // built without scrolling.
  void useTallSurface(WidgetTester tester) {
    tester.view.physicalSize = const Size(1170, 3600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  /// Captures Clipboard.setData payloads on the shared platform channel.
  void mockClipboard(WidgetTester tester, Map<String, Object?> sink) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final arguments = call.arguments as Map<dynamic, dynamic>;
          sink['text'] = arguments['text'];
        }
        return null;
      },
    );
  }

  /// find.byTooltip resolves to the inner RawTooltip rather than the button
  /// itself, so walk to the enclosing IconButton to inspect its callback.
  Finder iconButtonByTooltip(String message) => find.ancestor(
    of: find.byTooltip(message),
    matching: find.byType(IconButton),
  );

  CastPlaybackContext castContext() => CastPlaybackContext(
    drama: drama('d1', title: '测试短剧'),
    episode: Episode(const {
      'id': 'ep-1',
      'title': '第1集',
      'currentEpisode': 1,
    }, 1),
    episodeIndex: 0,
  );

  Future<LocalStore> storeWithContext() async {
    final store = await openStore();
    await LocalStoreCastContextStore(store).save(castContext());
    return store;
  }

  /// Turns the receiver on and pushes a running snapshot carrying a media URL,
  /// mirroring the post-cast state the URL card is designed to recover from.
  Future<void> turnOn(WidgetTester tester, _FakeHost host) async {
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    host.emit(_status(mediaUrl: 'http://127.0.0.1:9/cast.mp4'));
    // The broadcast controller delivers the event in a microtask that runs
    // after the first pump's frame; a second pump renders the snapshot so
    // finders observe the media URL immediately after turnOn returns.
    await tester.pump();
    await tester.pump();
  }

  String textFieldValue(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  group('disabled idle state', () {
    testWidgets(
      'shows switch, loopback ports, idle hint and no platform view',
      (tester) async {
        final store = await openStore();
        await tester.pumpWidget(boil(store, hostApi));

        expect(find.byType(SwitchListTile), findsOneWidget);
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse,
        );
        expect(find.text('启用虚拟电视'), findsOneWidget);
        expect(find.textContaining('19001'), findsOneWidget);
        expect(find.textContaining('18080'), findsOneWidget);
        expect(find.byKey(_viewKey), findsNothing);
        expect(find.textContaining('未开启'), findsOneWidget);
      },
    );

    testWidgets('does not call start/stop when opened with the flag off', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.pump();

      expect(hostApi.calls, isEmpty);
    });
  });

  group('toggling', () {
    testWidgets('turning on starts native, persists, and embeds the TV', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(hostApi.calls, contains('start'));
      expect(store.castVirtualReceiver, isTrue);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      expect(find.byKey(_viewKey), findsOneWidget);
    });

    testWidgets('turning off stops native, persists false, removes the view', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(find.byKey(_viewKey), findsOneWidget);

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(hostApi.calls, containsAll(['start', 'stop']));
      expect(store.castVirtualReceiver, isFalse);
      expect(find.byKey(_viewKey), findsNothing);
    });

    testWidgets(
      'a start failure keeps the switch off, flag false, and errors',
      (tester) async {
        final failing = _FakeHost(
          startError: PlatformException(
            code: 'CAST_START_FAILED',
            message: '端口占用',
          ),
        );
        final store = await openStore();
        await tester.pumpWidget(boil(store, failing));

        await tester.tap(find.byType(SwitchListTile));
        await tester.pumpAndSettle();

        expect(store.castVirtualReceiver, isFalse);
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse,
        );
        expect(find.byKey(_viewKey), findsNothing);
        expect(find.textContaining('启动失败'), findsOneWidget);
        expect(find.textContaining('端口占用'), findsOneWidget);
      },
    );

    testWidgets('a not-ready start (returns false) keeps the switch off', (
      tester,
    ) async {
      final notReady = _FakeHost(startResult: false);
      final store = await openStore();
      await tester.pumpWidget(boil(store, notReady));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(store.castVirtualReceiver, isFalse);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
      );
      expect(find.byKey(_viewKey), findsNothing);
      expect(find.textContaining('启动失败'), findsOneWidget);
      expect(find.textContaining('接收器未就绪'), findsOneWidget);
    });

    testWidgets('a non-platform start failure is reported by its message', (
      tester,
    ) async {
      final failing = _FakeHost(startError: StateError('接收器崩溃'));
      final store = await openStore();
      await tester.pumpWidget(boil(store, failing));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(store.castVirtualReceiver, isFalse);
      expect(find.textContaining('启动失败'), findsOneWidget);
      expect(find.textContaining('接收器崩溃'), findsOneWidget);
    });

    testWidgets('ignores taps while a start transition is in flight', (
      tester,
    ) async {
      final gated = _FakeHost(startGate: Completer<bool>());
      final store = await openStore();
      await tester.pumpWidget(boil(store, gated));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
        isNull,
      );

      gated.startGate!.complete(true);
      await tester.pumpAndSettle();
      expect(store.castVirtualReceiver, isTrue);
    });
  });

  group('status overlay', () {
    testWidgets('renders transport state, position, duration and volume', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      hostApi.emit(
        _status(
          position: 12,
          duration: 600,
          volume: 42,
          mediaUrl: 'http://127.0.0.1:9000/token/ep.mp4',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(_viewKey), findsOneWidget);
      expect(find.textContaining('播放中'), findsOneWidget);
      expect(find.textContaining('00:00:12'), findsOneWidget);
      expect(find.textContaining('00:10:00'), findsOneWidget);
      expect(find.textContaining('42'), findsWidgets);
      expect(find.textContaining('ep.mp4'), findsOneWidget);
    });

    testWidgets('shows muted state and paused transport label', (tester) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      hostApi.emit(_status(state: castStatePaused, volume: 0, muted: true));
      await tester.pumpAndSettle();

      expect(find.textContaining('已暂停'), findsOneWidget);
      expect(find.textContaining('静音'), findsOneWidget);
    });

    testWidgets('surfaces a platform error pushed on the status stream', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      hostApi.emitError(
        PlatformException(code: 'CAST_STATUS', message: '状态通道断开'),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('状态通道断开'), findsOneWidget);
    });

    testWidgets('stringifies a non-platform status stream error', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      hostApi.emitError(StateError('事件流异常'));
      await tester.pumpAndSettle();

      expect(find.textContaining('事件流异常'), findsOneWidget);
    });
  });

  group('lifecycle and reconciliation', () {
    testWidgets('leaving the page while running keeps the receiver alive', (
      tester,
    ) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(find.byKey(_viewKey), findsOneWidget);

      // Replace the page (simulates Navigator pop disposing the State).
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      await tester.pump();

      expect(hostApi.calls, isNot(contains('stop')));
      expect(hostApi.streamCanceled, isTrue);
    });

    testWidgets('flag on + native dead on entry restarts the receiver', (
      tester,
    ) async {
      final store = await openStore();
      await store.setCastVirtualReceiver(true);
      final api = _FakeHost(running: false);

      await tester.pumpWidget(boil(store, api));
      await tester.pumpAndSettle();

      expect(api.calls, containsAll(['isRunning', 'start']));
      expect(store.castVirtualReceiver, isTrue);
      expect(find.byKey(_viewKey), findsOneWidget);
    });

    testWidgets('flag on + native already running does not restart', (
      tester,
    ) async {
      final store = await openStore();
      await store.setCastVirtualReceiver(true);
      final api = _FakeHost(running: true);

      await tester.pumpWidget(boil(store, api));
      await tester.pumpAndSettle();

      expect(api.calls, ['isRunning']);
      expect(find.byKey(_viewKey), findsNothing);

      api.emit(_status());
      await tester.pumpAndSettle();
      expect(find.byKey(_viewKey), findsOneWidget);
    });
  });

  group('platform seam', () {
    testWidgets(
      'default seam is a UiKitView bound to the registered viewType',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          await tester.pumpWidget(
            const MaterialApp(home: Scaffold(body: VirtualTvPlatformView())),
          );

          final uiKit = tester.widget<UiKitView>(find.byType(UiKitView));
          expect(uiKit.viewType, castReceiverViewType);
        } finally {
          // Reset inside the body: the foundation invariant is checked before
          // addTearDown runs.
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('lan exit self-check card', () {
    testWidgets('shows the idle exit with only the start action enabled', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(boil(store, hostApi, repository: lan));

      expect(find.text('局域网投屏出口（自检）'), findsOneWidget);
      expect(find.text('未运行'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '启动出口'))
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '停止出口'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('starting shows the bound address and stopping returns idle', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      expect(lan.starts, 1);
      expect(find.text('运行中'), findsOneWidget);
      expect(find.textContaining('192.168.1.5:53120'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '停止出口'))
            .onPressed,
        isNotNull,
      );

      await tester.tap(find.widgetWithText(FilledButton, '停止出口'));
      await tester.pumpAndSettle();

      expect(lan.stops, 1);
      expect(find.text('未运行'), findsOneWidget);
      expect(find.textContaining('192.168.1.5:53120'), findsNothing);
    });

    testWidgets('a stop failure keeps the endpoint and surfaces the cause', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      lan.stopError = AppFailure('出口停止失败');
      await tester.tap(find.widgetWithText(FilledButton, '停止出口'));
      await tester.pumpAndSettle();

      expect(find.textContaining('出口停止失败'), findsOneWidget);
      // The endpoint is retained and the action stays available for retry.
      expect(find.text('运行中'), findsOneWidget);
      expect(find.textContaining('192.168.1.5:53120'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '停止出口'))
            .onPressed,
        isNotNull,
      );
      expect(lan.stops, 0);

      // Recovery: once the core call succeeds again, stopping returns to idle.
      lan.stopError = null;
      await tester.tap(find.widgetWithText(FilledButton, '停止出口'));
      await tester.pumpAndSettle();
      expect(lan.stops, 1);
      expect(find.text('未运行'), findsOneWidget);
    });

    testWidgets('a start failure is reported inside the card', (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository()..startError = AppFailure('无法启动局域网投屏出口');

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      expect(find.textContaining('无法启动局域网投屏出口'), findsOneWidget);
      expect(find.text('未运行'), findsOneWidget);
    });

    testWidgets('leaving the page after a self-check start stops the exit', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppScope(repository: lan, child: const SizedBox()),
          ),
        ),
      );
      await tester.pump();

      expect(lan.stops, 1);
    });
  });

  group('playback health self-check card', () {
    testWidgets('shows an empty hint before the first refresh', (tester) async {
      useTallSurface(tester);
      final store = await openStore();

      await tester.pumpWidget(boil(store, hostApi));

      expect(find.text('播放自检'), findsOneWidget);
      expect(find.text('尚未采集，点右上角刷新'), findsOneWidget);
    });

    testWidgets('refresh collects the seven health signals', (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;

      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(hostApi.playbackCalls, 1);
      expect(find.text('运行中'), findsWidgets);
      expect(find.text('已挂载'), findsOneWidget);
      expect(find.text('已加载'), findsOneWidget);
      expect(find.text('就绪'), findsOneWidget);
      expect(find.text('播放中'), findsWidgets);
      expect(find.text('已出帧'), findsOneWidget);
      expect(find.text('100 × 56'), findsOneWidget);
    });

    testWidgets('rebind rebinds the views and refreshes health', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;

      await tester.pumpWidget(boil(store, hostApi));
      // The receiver running state arrives over the status stream; emit a
      // running snapshot so the rebind button (gated on _running) is enabled.
      hostApi.emit(_status(running: true));
      await tester.pump();
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '重新绑定画面'));
      await tester.pumpAndSettle();

      expect(hostApi.rebindCalls, 1);
      expect(hostApi.playbackCalls, 2);
    });

    testWidgets('rebind button is disabled while the receiver is off', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();

      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '重新绑定画面'),
      );
      expect(button.onPressed, isNull);
      expect(hostApi.rebindCalls, 0);
    });

    testWidgets('a health-channel failure is surfaced inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final failing = _FakeHost(
        running: true,
        playbackHealthError: PlatformException(
          code: 'HEALTH_FAILED',
          message: '引擎未响应',
        ),
      );

      await tester.pumpWidget(boil(store, failing));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(find.textContaining('引擎未响应'), findsOneWidget);
    });

    testWidgets('a non-platform health error is stringified inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final failing = _FakeHost(
        running: true,
        playbackHealthError: StateError('通道断线'),
      );

      await tester.pumpWidget(boil(store, failing));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(find.textContaining('通道断线'), findsOneWidget);
    });

    testWidgets('a rebind platform error is surfaced and does not refresh', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;
      hostApi.rebindError = PlatformException(
        code: 'REBIND_FAILED',
        message: '重绑失败',
      );

      await tester.pumpWidget(boil(store, hostApi));
      hostApi.emit(_status(running: true));
      await tester.pump();
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '重新绑定画面'));
      await tester.pumpAndSettle();

      expect(hostApi.rebindCalls, 1);
      expect(hostApi.playbackCalls, 1);
      expect(find.textContaining('重绑失败'), findsOneWidget);
    });

    testWidgets('a rebind generic error is surfaced and does not refresh', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;
      hostApi.rebindError = StateError('视图已销毁');

      await tester.pumpWidget(boil(store, hostApi));
      hostApi.emit(_status(running: true));
      await tester.pump();
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '重新绑定画面'));
      await tester.pumpAndSettle();

      expect(hostApi.rebindCalls, 1);
      expect(hostApi.playbackCalls, 1);
      expect(find.textContaining('视图已销毁'), findsOneWidget);
    });

    testWidgets('renders failed and unknown item status labels', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;
      hostApi.playbackHealthResult = const CastPlaybackHealth(
        running: true,
        engineMounted: true,
        hasCurrentItem: true,
        itemStatus: 'failed',
        timeControlStatus: 'paused',
        viewCount: 1,
        readyForDisplayCount: 0,
        layerWidth: 0,
        layerHeight: 0,
        position: 0,
        duration: 0,
      );

      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(find.text('失败'), findsOneWidget);

      hostApi.playbackHealthResult = const CastPlaybackHealth(
        running: true,
        engineMounted: true,
        hasCurrentItem: true,
        itemStatus: 'unknown',
        timeControlStatus: 'paused',
        viewCount: 1,
        readyForDisplayCount: 0,
        layerWidth: 0,
        layerHeight: 0,
        position: 0,
        duration: 0,
      );
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(find.text('未知'), findsOneWidget);
    });

    testWidgets('renders the waiting time-control label', (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.running = true;
      hostApi.playbackHealthResult = const CastPlaybackHealth(
        running: true,
        engineMounted: true,
        hasCurrentItem: true,
        itemStatus: 'readyToPlay',
        timeControlStatus: 'waiting',
        viewCount: 1,
        readyForDisplayCount: 0,
        layerWidth: 0,
        layerHeight: 0,
        position: 0,
        duration: 0,
      );

      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byTooltip('刷新自检'));
      await tester.pumpAndSettle();

      expect(find.text('等待中'), findsOneWidget);
    });
  });

  group('standalone url playback card', () {
    testWidgets('renders the card with both actions disabled while off', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();

      await tester.pumpWidget(boil(store, hostApi));

      expect(find.text('URL 播放'), findsOneWidget);
      expect(textFieldValue(tester), isEmpty);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '播放 URL'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '暂无投屏记录'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('prefills media url and re-syncs until focused or edited', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);
      expect(textFieldValue(tester), 'http://127.0.0.1:9/cast.mp4');

      hostApi.emit(_status(mediaUrl: 'http://127.0.0.1:9/cast2.mp4'));
      await tester.pump();
      expect(textFieldValue(tester), 'http://127.0.0.1:9/cast2.mp4');

      // A stopped snapshot (null url) preserves the last editable value.
      hostApi.emit(_status(mediaUrl: null));
      await tester.pump();
      expect(textFieldValue(tester), 'http://127.0.0.1:9/cast2.mp4');

      // Focus alone freezes external sync.
      hostApi.emit(_status(mediaUrl: 'http://127.0.0.1:9/cast2.mp4'));
      await tester.pump();
      await tester.tap(find.byType(TextField));
      await tester.pump();
      hostApi.emit(_status(mediaUrl: 'http://127.0.0.1:9/cast3.mp4'));
      await tester.pump();
      expect(textFieldValue(tester), 'http://127.0.0.1:9/cast2.mp4');

      // Once edited, receiver status never overwrites the user's input.
      await tester.enterText(
        find.byType(TextField),
        'https://example.test/manual.mp4',
      );
      await tester.pump();
      hostApi.emit(_status(mediaUrl: 'http://127.0.0.1:9/cast4.mp4'));
      await tester.pump();
      expect(textFieldValue(tester), 'https://example.test/manual.mp4');
    });

    testWidgets('rejects a non-http(s) url with a Chinese error, no channel', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.enterText(find.byType(TextField), 'ftp://host/a.mp4');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '播放 URL'));
      await tester.pump();

      expect(hostApi.playUrlCalls, 0);
      expect(find.text('请输入合法的 http(s) 播放地址'), findsOneWidget);
    });

    testWidgets('plays a valid url once with the exact argument', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.enterText(
        find.byType(TextField),
        'https://example.test/a.mp4',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '播放 URL'));
      await tester.pumpAndSettle();

      expect(hostApi.playUrlCalls, 1);
      expect(hostApi.playUrlArguments, ['https://example.test/a.mp4']);
      expect(find.text('已下发播放地址，虚拟电视开始播放'), findsOneWidget);
    });

    testWidgets('surfaces a host platform exception inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.playUrlError = PlatformException(
        code: 'CAST_RECEIVER_NOT_RUNNING',
        message: '接收器未运行',
      );
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.enterText(
        find.byType(TextField),
        'https://example.test/a.mp4',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '播放 URL'));
      await tester.pumpAndSettle();

      expect(hostApi.playUrlCalls, 1);
      expect(find.text('接收器未运行'), findsOneWidget);
      expect(find.textContaining('已下发播放地址'), findsNothing);
    });

    testWidgets('stringifies a non-platform play error inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.playUrlError = StateError('通道断开');
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.enterText(
        find.byType(TextField),
        'https://example.test/a.mp4',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '播放 URL'));
      await tester.pumpAndSettle();

      expect(find.textContaining('播放失败'), findsOneWidget);
      expect(find.textContaining('通道断开'), findsOneWidget);
    });

    testWidgets('replay stays disabled without a persisted context', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '暂无投屏记录'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('replay resolves a fresh plaintext plan and plays it', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository();
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(repository.resolveCalls, [(drama: 'hongguo:d1', episode: 'ep-1')]);
      expect(hostApi.playUrlArguments, ['http://127.0.0.1:9/replay-1.mp4']);
      expect(repository.releases, isEmpty);
      expect(find.textContaining('已重新解析并播放：第1集'), findsOneWidget);
      expect(textFieldValue(tester), 'http://127.0.0.1:9/replay-1.mp4');
    });

    testWidgets('replay releases the previous session before a fresh play', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository();
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      hostApi.onPlayUrl = (url) => repository.log.add('playUrl:$url');
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(hostApi.playUrlCalls, 2);
      expect(repository.log, [
        'resolve:1',
        'playUrl:http://127.0.0.1:9/replay-1.mp4',
        'resolve:2',
        'release:replay-session-1',
        'playUrl:http://127.0.0.1:9/replay-2.mp4',
      ]);
      // The newest session stays held until dispose; only the old one is gone.
      expect(repository.releases, ['replay-session-1']);
    });

    testWidgets('an encrypted plan is released, never played, with Chinese', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository()..encrypted = true;
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(repository.releases, ['replay-session-1']);
      expect(hostApi.playUrlCalls, 0);
      expect(find.text('当前集暂不支持投屏，请稍后重试或换一集'), findsOneWidget);
    });

    testWidgets('an empty-url plan is rejected and released the same way', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository()..emptyUrl = true;
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(repository.releases, ['replay-session-1']);
      expect(hostApi.playUrlCalls, 0);
      expect(find.text('当前集暂不支持投屏，请稍后重试或换一集'), findsOneWidget);
    });

    testWidgets('a resolve failure maps to Chinese and never reaches host', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository()
        ..resolveError = AppFailure('context canceled');
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(hostApi.playUrlCalls, 0);
      expect(repository.releases, isEmpty);
      expect(find.text('网络不佳，投屏连接中断，请重试'), findsOneWidget);
    });

    testWidgets(
      'a playUrl failure releases the fresh session and shows cause',
      (tester) async {
        useTallSurface(tester);
        final store = await storeWithContext();
        final repository = _ReplayRepository();
        hostApi.playUrlError = PlatformException(
          code: 'CAST_INVALID_URL',
          message: '地址无法播放',
        );
        await tester.pumpWidget(boil(store, hostApi, repository: repository));
        await turnOn(tester, hostApi);

        await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
        await tester.pumpAndSettle();

        expect(repository.releases, ['replay-session-1']);
        expect(find.text('地址无法播放'), findsOneWidget);
        expect(find.textContaining('已重新解析并播放'), findsNothing);
      },
    );

    testWidgets('a release failure during replay does not block playback', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository();
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();
      repository.releaseThrows = true;
      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(hostApi.playUrlCalls, 2);
      expect(repository.releases, contains('replay-session-1'));
      // Restore so the dispose-time release of the held session stays clean.
      repository.releaseThrows = false;
    });

    testWidgets('leaving the page releases the held replay session', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository();
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);
      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();
      expect(repository.releases, isEmpty);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppScope(repository: repository, child: const SizedBox()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(repository.releases, contains('replay-session-1'));
    });

    testWidgets('a generic replay play failure is stringified and released', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await storeWithContext();
      final repository = _ReplayRepository();
      hostApi.playUrlError = StateError('接收器崩溃');
      await tester.pumpWidget(boil(store, hostApi, repository: repository));
      await turnOn(tester, hostApi);

      await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
      await tester.pumpAndSettle();

      expect(repository.releases, ['replay-session-1']);
      expect(find.textContaining('播放失败'), findsOneWidget);
      expect(find.textContaining('接收器崩溃'), findsOneWidget);
      expect(find.textContaining('已重新解析并播放'), findsNothing);
    });

    testWidgets(
      'disposing while playUrl is in flight releases the fresh plan',
      (tester) async {
        useTallSurface(tester);
        final store = await storeWithContext();
        final repository = _ReplayRepository();
        final gate = Completer<void>();
        hostApi.playUrlGate = gate;
        await tester.pumpWidget(boil(store, hostApi, repository: repository));
        await turnOn(tester, hostApi);

        await tester.tap(find.widgetWithText(FilledButton, '重播当前剧集'));
        await tester.pump();
        await tester.pump();
        expect(hostApi.playUrlCalls, 1);
        expect(repository.releases, isEmpty);

        // Leave the page while the receiver call is still pending.
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: SizedBox())),
        );
        await tester.pump();
        gate.complete();
        await tester.pump();
        await tester.pump();

        // The unmounted branch revokes the fresh plan; no setState fires
        // after dispose and the dispose-time guard has nothing left to
        // release.
        expect(repository.releases, ['replay-session-1']);
      },
    );
  });

  group('copyable current media', () {
    testWidgets('selectable url is shown with a working copy action', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final clipboard = <String, Object?>{};
      await tester.pumpWidget(boil(store, hostApi));
      mockClipboard(tester, clipboard);
      await turnOn(tester, hostApi);

      final selectable = tester.widget<SelectableText>(
        find.byType(SelectableText),
      );
      expect(selectable.data, 'http://127.0.0.1:9/cast.mp4');

      await tester.tap(find.byTooltip('复制媒体地址'));
      await tester.pumpAndSettle();

      expect(clipboard['text'], 'http://127.0.0.1:9/cast.mp4');
      expect(find.text('已复制媒体地址'), findsOneWidget);
    });

    testWidgets('copy action is disabled while no media is present', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(find.text('暂无投屏内容'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(iconButtonByTooltip('复制媒体地址'))
            .onPressed,
        isNull,
      );
    });
  });

  group('transport card', () {
    const seekKey = ValueKey<String>('transport-seek-slider');
    const volumeKey = ValueKey<String>('transport-volume-slider');

    testWidgets('renders every control disabled while the receiver is off', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));

      expect(find.text('播控'), findsOneWidget);
      expect(
        tester.widget<IconButton>(iconButtonByTooltip('暂停')).onPressed,
        isNull,
      );
      expect(
        tester.widget<IconButton>(iconButtonByTooltip('继续播放')).onPressed,
        isNull,
      );
      expect(
        tester.widget<IconButton>(iconButtonByTooltip('停止')).onPressed,
        isNull,
      );
      expect(tester.widget<Slider>(find.byKey(seekKey)).onChanged, isNull);
      expect(tester.widget<Slider>(find.byKey(volumeKey)).onChanged, isNull);
    });

    testWidgets('pause resume and stop forward to the host once each', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('暂停'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('继续播放'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('停止'));
      await tester.pumpAndSettle();

      expect(hostApi.pauseCalls, 1);
      expect(hostApi.resumeCalls, 1);
      expect(hostApi.stopCalls, 1);
    });

    testWidgets('dragging the seek slider commits an in-range position', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);
      hostApi.emit(_status(position: 12, duration: 600, mediaUrl: 'http://127.0.0.1:9/cast.mp4'));
      await tester.pump();

      await tester.drag(find.byKey(seekKey), const Offset(160, 0));
      await tester.pumpAndSettle();

      expect(hostApi.seekCalls, hasLength(1));
      expect(hostApi.seekCalls.single, inInclusiveRange(0.0, 600.0));
    });

    testWidgets('dragging the volume slider commits a 0..100 int', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.drag(find.byKey(volumeKey), const Offset(120, 0));
      await tester.pumpAndSettle();

      expect(hostApi.volumeCalls, hasLength(1));
      expect(hostApi.volumeCalls.single, inInclusiveRange(0, 100));
    });

    testWidgets('a platform failure is shown in Chinese inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.transportError = PlatformException(
        code: 'CAST_RECEIVER_NOT_RUNNING',
        message: '虚拟电视未运行，请先启用接收器',
      );
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('暂停'));
      await tester.pumpAndSettle();

      expect(find.textContaining('虚拟电视未运行'), findsOneWidget);
    });

    testWidgets('a generic failure is stringified inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.transportError = StateError('播控通道断开');
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('停止'));
      await tester.pumpAndSettle();

      expect(find.textContaining('播控失败'), findsOneWidget);
      expect(find.textContaining('播控通道断开'), findsOneWidget);
    });
  });

  group('media analysis card', () {
    testWidgets('analysis is disabled and hinted while no media exists', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));

      expect(find.text('媒体分析'), findsOneWidget);
      expect(find.text('暂无当前媒体，投屏或播放后可分析'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(iconButtonByTooltip('分析当前媒体'))
            .onPressed,
        isNull,
      );
      expect(hostApi.analyzeCalls, 0);
    });

    testWidgets('analyzes the current media and renders every result row', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('分析当前媒体'));
      await tester.pumpAndSettle();

      expect(hostApi.analyzeCalls, 1);
      expect(hostApi.analyzeArguments, ['http://127.0.0.1:9/cast.mp4']);
      expect(find.textContaining('H.265/HEVC'), findsOneWidget);
      expect(find.textContaining('Main 4.0'), findsOneWidget);
      expect(find.textContaining('1920 × 1080'), findsOneWidget);
      expect(find.textContaining('29.97 fps'), findsOneWidget);
      expect(find.textContaining('1.5 Mbps'), findsOneWidget);
      expect(find.textContaining('AAC'), findsOneWidget);
      expect(find.textContaining('44100 Hz'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '复制分析信息'), findsOneWidget);
    });

    testWidgets('copy report puts the full Chinese report on the clipboard', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      final clipboard = <String, Object?>{};
      await tester.pumpWidget(boil(store, hostApi));
      mockClipboard(tester, clipboard);
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('分析当前媒体'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '复制分析信息'));
      await tester.pumpAndSettle();

      final report = clipboard['text']! as String;
      expect(report, contains('H.265/HEVC'));
      expect(report, contains('1920 × 1080'));
      expect(report, contains('AAC'));
      expect(find.text('已复制分析信息'), findsOneWidget);
    });

    testWidgets('a partial payload renders only the available rows', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.analyzeResult = const CastMediaProbeInfo(
        bitRate: 256000,
        frameRate: 30,
      );
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('分析当前媒体'));
      await tester.pumpAndSettle();

      expect(find.textContaining('视频编码'), findsNothing);
      expect(find.textContaining('音频编码'), findsNothing);
      expect(find.textContaining('256 kbps'), findsOneWidget);
      expect(find.textContaining('30 fps'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '复制分析信息'), findsOneWidget);
    });

    testWidgets('a platform failure is shown in Chinese inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.analyzeError = PlatformException(
        code: 'CAST_MEDIA_ANALYZE_FAILED',
        message: '媒体分析失败：无法读取媒体轨道',
      );
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('分析当前媒体'));
      await tester.pumpAndSettle();

      expect(find.textContaining('无法读取媒体轨道'), findsOneWidget);
      expect(hostApi.analyzeCalls, 1);
    });

    testWidgets('a generic failure is stringified inside the card', (
      tester,
    ) async {
      useTallSurface(tester);
      final store = await openStore();
      hostApi.analyzeError = StateError('分析通道断开');
      await tester.pumpWidget(boil(store, hostApi));
      await turnOn(tester, hostApi);

      await tester.tap(find.byTooltip('分析当前媒体'));
      await tester.pumpAndSettle();

      expect(find.textContaining('媒体分析失败'), findsOneWidget);
      expect(find.textContaining('分析通道断开'), findsOneWidget);
    });
  });
}
