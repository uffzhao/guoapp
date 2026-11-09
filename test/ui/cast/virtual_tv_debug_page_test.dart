import 'dart:async';

import 'package:duanju_app/cast/cast_lan_exit.dart';
import 'package:duanju_app/cast/virtual_receiver_host.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/local_store.dart';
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
  });

  bool running;
  final Object? startError;
  final Completer<bool>? startGate;
  final bool startResult;
  final calls = <String>[];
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
  }) =>
      MaterialApp(
        home: Scaffold(
          body: AppScope(
            repository: repository ?? FakeRepository(),
            child: VirtualTvDebugPage(
              store: store,
              host: host,
              viewBuilder: view,
            ),
          ),
        ),
      );

  setUp(() => hostApi = _FakeHost());

  group('disabled idle state', () {
    testWidgets('shows switch, loopback ports, idle hint and no platform view',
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
    });

    testWidgets('does not call start/stop when opened with the flag off',
        (tester) async {
      final store = await openStore();
      await tester.pumpWidget(boil(store, hostApi));
      await tester.pump();

      expect(hostApi.calls, isEmpty);
    });
  });

  group('toggling', () {
    testWidgets('turning on starts native, persists, and embeds the TV',
        (tester) async {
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

    testWidgets('turning off stops native, persists false, removes the view',
        (tester) async {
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

    testWidgets('a start failure keeps the switch off, flag false, and errors',
        (tester) async {
      final failing = _FakeHost(
        startError: PlatformException(code: 'CAST_START_FAILED', message: '端口占用'),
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
    });

    testWidgets('a not-ready start (returns false) keeps the switch off',
        (tester) async {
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

    testWidgets('a non-platform start failure is reported by its message',
        (tester) async {
      final failing = _FakeHost(startError: StateError('接收器崩溃'));
      final store = await openStore();
      await tester.pumpWidget(boil(store, failing));

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      expect(store.castVirtualReceiver, isFalse);
      expect(find.textContaining('启动失败'), findsOneWidget);
      expect(find.textContaining('接收器崩溃'), findsOneWidget);
    });

    testWidgets('ignores taps while a start transition is in flight',
        (tester) async {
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
    testWidgets('renders transport state, position, duration and volume',
        (tester) async {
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

      hostApi.emit(
        _status(state: castStatePaused, volume: 0, muted: true),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('已暂停'), findsOneWidget);
      expect(find.textContaining('静音'), findsOneWidget);
    });

    testWidgets('surfaces a platform error pushed on the status stream',
        (tester) async {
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

    testWidgets('stringifies a non-platform status stream error',
        (tester) async {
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
    testWidgets('leaving the page while running keeps the receiver alive',
        (tester) async {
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

    testWidgets('flag on + native dead on entry restarts the receiver',
        (tester) async {
      final store = await openStore();
      await store.setCastVirtualReceiver(true);
      final api = _FakeHost(running: false);

      await tester.pumpWidget(boil(store, api));
      await tester.pumpAndSettle();

      expect(api.calls, containsAll(['isRunning', 'start']));
      expect(store.castVirtualReceiver, isTrue);
      expect(find.byKey(_viewKey), findsOneWidget);
    });

    testWidgets('flag on + native already running does not restart',
        (tester) async {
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
    testWidgets('default seam is a UiKitView bound to the registered viewType',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(body: VirtualTvPlatformView()),
          ),
        );

        final uiKit = tester.widget<UiKitView>(find.byType(UiKitView));
        expect(uiKit.viewType, castReceiverViewType);
      } finally {
        // Reset inside the body: the foundation invariant is checked before
        // addTearDown runs.
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('lan exit self-check card', () {
    // The card sits below the 16:9 surface and status card; give the lazy
    // ListView a tall viewport so every child is built without scrolling.
    void useTallSurface(WidgetTester tester) {
      tester.view.physicalSize = const Size(1170, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets('shows the idle exit with only the start action enabled',
        (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(
        boil(store, hostApi, repository: lan),
      );

      expect(find.text('局域网投屏出口（自检）'), findsOneWidget);
      expect(find.text('未运行'), findsOneWidget);
      expect(
        tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, '启动出口'),
        ).onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, '停止出口'),
            )
            .onPressed,
        isNull,
      );
    });

    testWidgets('starting shows the bound address and stopping returns idle',
        (tester) async {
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
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, '停止出口'),
            )
            .onPressed,
        isNotNull,
      );

      await tester.tap(find.widgetWithText(FilledButton, '停止出口'));
      await tester.pumpAndSettle();

      expect(lan.stops, 1);
      expect(find.text('未运行'), findsOneWidget);
      expect(find.textContaining('192.168.1.5:53120'), findsNothing);
    });

    testWidgets('a stop failure keeps the endpoint and surfaces the cause',
        (tester) async {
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
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, '停止出口'),
            )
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

    testWidgets('a start failure is reported inside the card',
        (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository()
        ..startError = AppFailure('无法启动局域网投屏出口');

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      expect(find.textContaining('无法启动局域网投屏出口'), findsOneWidget);
      expect(find.text('未运行'), findsOneWidget);
    });

    testWidgets('leaving the page after a self-check start stops the exit',
        (tester) async {
      useTallSurface(tester);
      final store = await openStore();
      final lan = _LanRepository();

      await tester.pumpWidget(boil(store, hostApi, repository: lan));
      await tester.tap(find.widgetWithText(OutlinedButton, '启动出口'));
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppScope(
              repository: lan,
              child: const SizedBox(),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(lan.stops, 1);
    });
  });
}
