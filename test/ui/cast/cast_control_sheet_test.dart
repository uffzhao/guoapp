import 'dart:async';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_dlna_client.dart';
import 'package:duanju_app/cast/cast_service.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:duanju_app/ui/cast/cast_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_player.dart';
import '../../support/fakes.dart';

class _IdleSsdp implements CastSsdpTransport {
  final StreamController<SsdpReply> controller =
      StreamController<SsdpReply>.broadcast();

  @override
  Stream<SsdpReply> get replies => controller.stream;

  @override
  CastDiscoveryMode get mode => CastDiscoveryMode.physicalLan;

  @override
  void search({String st = mediaRendererDeviceType, int mx = 2}) {}

  @override
  Future<void> dispose() async {}
}

class _NoopTransport implements SoapTransport {
  @override
  void close() {}

  @override
  Future<String> post(
    Uri url, {
    required String soapAction,
    required String body,
    Duration timeout = const Duration(seconds: 5),
  }) async => '';
}

class _PanelClient extends DlnaClient {
  _PanelClient(super.device) : super(transport: _NoopTransport());

  final List<String> calls = <String>[];
  PositionInfo info = const PositionInfo(
    position: Duration(seconds: 12),
    duration: Duration(minutes: 3),
  );
  DlnaTransportState transport = DlnaTransportState.playing;
  int volumeValue = 42;
  Object? failure;
  Completer<void>? stopGate;

  void _maybeFail() {
    if (failure != null) throw DlnaControlException('$failure');
  }

  @override
  Future<void> setUri(String uri, {String title = ''}) async {
    calls.add('setUri:$uri#$title');
    _maybeFail();
  }

  @override
  Future<void> play() async {
    calls.add('play');
    _maybeFail();
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    _maybeFail();
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    final gate = stopGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add('seek:${position.inSeconds}');
  }

  @override
  Future<PositionInfo> getPositionInfo() async {
    _maybeFail();
    return info;
  }

  @override
  Future<DlnaTransportState> getTransportInfo() async {
    _maybeFail();
    return transport;
  }

  @override
  Future<void> setVolume(int volume) async {
    calls.add('setVolume:$volume');
  }

  @override
  Future<int> getVolume() async {
    _maybeFail();
    return volumeValue;
  }

  @override
  void close() {}
}

class _PanelRepository extends FakeRepository {
  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    return PlaybackPlan(
      url: 'http://127.0.0.1:9/cast-${episode.number}.mp4',
      session: 'cast-session-${episode.number}',
    );
  }

  @override
  Future<void> release(String session) async {}
}

final _tvDevice = CastDevice(
  usn: 'uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1',
  udn: 'uuid:tv-1',
  friendlyName: '红果鉴虚拟电视',
  location: Uri.parse('http://127.0.0.1:18080/description.xml'),
  baseUrl: Uri.parse('http://127.0.0.1:18080'),
  avTransportControlUrl:
      Uri.parse('http://127.0.0.1:18080/control/avtransport'),
  renderingControlUrl:
      Uri.parse('http://127.0.0.1:18080/control/rendering'),
);

void main() {
  late _IdleSsdp ssdp;
  late CastDiscovery discovery;
  late _PanelRepository repository;
  late DramaDetail detail;
  late _PanelClient client;
  late LocalStore store;
  final outcomes = <CastDisconnectOutcome>[];

  CastService buildService({
    Duration pollInterval = const Duration(milliseconds: 100),
    int maxPollFailures = 3,
  }) {
    final service = CastService(
      repository: repository,
      discovery: discovery,
      pollInterval: pollInterval,
      maxPollFailures: maxPollFailures,
      clientFactory: (_) => client,
    );
    addTearDown(service.dispose);
    return service;
  }

  Future<CastService> connectService({
    int index = 0,
    Duration pollInterval = const Duration(milliseconds: 100),
    int maxPollFailures = 3,
  }) async {
    final cast = buildService(
      pollInterval: pollInterval,
      maxPollFailures: maxPollFailures,
    );
    final ok = await cast.connect(
      device: _tvDevice,
      plan: const PlaybackPlan(
        url: 'http://127.0.0.1:9/local.mp4',
        session: 'local-session',
      ),
      drama: detail.drama,
      episodes: detail.episodes,
      index: index,
    );
    assert(ok);
    return cast;
  }

  Future<void> openPanel(WidgetTester tester, CastService cast) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(colorSchemeSeed: const Color(0xFF6750A4)),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showCastControlSheet(
                context,
                cast: cast,
                store: store,
                onDisconnected: outcomes.add,
              ),
              child: const Text('panel'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('panel'));
    await tester.pump();
    // Settle the modal sheet entrance animation so hit testing lands.
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<(PlaybackSession, FakePlayer)> openLocalSession() async {
    final player = FakePlayer();
    final session = PlaybackSession(
      repository: repository,
      store: store,
      detail: detail,
      player: player,
      index: 0,
    );
    addTearDown(session.dispose);
    await pumpEventQueue();
    player.progress(
      const Duration(seconds: 5),
      duration: const Duration(seconds: 100),
    );
    await pumpEventQueue();
    return (session, player);
  }

  Finder sliderWith(double max) =>
      find.byWidgetPredicate((w) => w is Slider && w.max == max);

  setUp(() async {
    ssdp = _IdleSsdp();
    discovery = CastDiscovery(
      ssdp: ssdp,
      fetchDescription: (_) async => '',
      scanDuration: const Duration(milliseconds: 80),
    );
    repository = _PanelRepository();
    client = _PanelClient(_tvDevice);
    detail = dramaDetail(drama('d1', title: '测试短剧'), count: 3);
    store = await openStore();
    outcomes.clear();
  });

  testWidgets('header, episode, seek labels and volume reflect the session',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    expect(find.text('红果鉴虚拟电视'), findsOneWidget);
    expect(find.text('投屏中'), findsOneWidget);
    expect(find.text('第1集'), findsOneWidget);
    expect(find.text('00:00:12'), findsOneWidget);
    expect(find.text('00:03:00'), findsOneWidget);
    expect(find.text('42'), findsOneWidget);
    expect(find.byTooltip('暂停'), findsOneWidget);
    expect(find.byIcon(Icons.volume_down_rounded), findsOneWidget);

    await cast.disconnect();
  });

  testWidgets('pause then play follow the polled renderer state',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    expect(client.calls.last, 'pause');

    client.transport = DlnaTransportState.paused;
    await tester.pump(const Duration(milliseconds: 130));
    await tester.pump();
    expect(find.byTooltip('播放'), findsOneWidget);

    await tester.tap(find.byTooltip('播放'));
    await tester.pump();
    expect(client.calls.last, 'play');

    await cast.disconnect();
  });

  testWidgets('seek slider sends the dragged position on release',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    final rect = tester.getRect(sliderWith(180));
    await tester.tapAt(Offset(rect.center.dx, rect.center.dy));
    await tester.pump();

    // The service applies the seek optimistically, so panel and SOAP target
    // agree regardless of exact slider hit-test geometry.
    expect(cast.position.inSeconds, inInclusiveRange(80, 100));
    expect(client.calls, contains('seek:${cast.position.inSeconds}'));
    expect(find.text('00:03:00'), findsOneWidget);

    await cast.disconnect();
  });

  testWidgets('next episode loads a new URI and updates the title',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    await tester.tap(find.byTooltip('下一集'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(cast.episodeIndex, 1);
    expect(find.text('第2集'), findsOneWidget);
    expect(
      client.calls,
      contains('setUri:http://127.0.0.1:9/cast-2.mp4#第2集'),
    );
    expect(client.calls.last, 'play');

    await cast.disconnect();
  });

  testWidgets('next episode is disabled on the last episode',
      (tester) async {
    final cast = await connectService(index: 2);
    await openPanel(tester, cast);

    final button = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.skip_next_rounded),
    );
    expect(button.onPressed, isNull);

    await cast.disconnect();
  });

  testWidgets('volume slider sends SetVolume on change and on release',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    // Continuous drag: throttled trailing commit while the pointer is down.
    final rect = tester.getRect(sliderWith(100));
    final gesture = await tester.startGesture(
      rect.centerLeft.translate(20, 0),
    );
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump(const Duration(milliseconds: 140));
    expect(
      client.calls.where((call) => call.startsWith('setVolume:')),
      isNotEmpty,
    );

    // Release near the right end: final value committed immediately.
    await gesture.moveTo(
      Offset(rect.left + rect.width * 0.92, rect.center.dy),
    );
    await gesture.up();
    await tester.pump();
    expect(cast.volume, greaterThanOrEqualTo(80));
    expect(client.calls.last, 'setVolume:${cast.volume}');

    await cast.disconnect();
  });

  testWidgets('shows the muted icon when renderer volume is zero',
      (tester) async {
    client.volumeValue = 0;
    final cast = await connectService();
    await openPanel(tester, cast);

    expect(find.byIcon(Icons.volume_off_rounded), findsOneWidget);
    expect(find.text('0'), findsOneWidget);

    await cast.disconnect();
  });

  testWidgets('polling refreshes position, play state and volume',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    client.info = const PositionInfo(
      position: Duration(seconds: 30),
      duration: Duration(minutes: 3),
    );
    client.transport = DlnaTransportState.paused;
    client.volumeValue = 18;
    await tester.pump(const Duration(milliseconds: 130));
    await tester.pump();

    expect(find.text('00:00:30'), findsOneWidget);
    expect(find.text('18'), findsOneWidget);
    expect(find.byTooltip('播放'), findsOneWidget);

    await cast.disconnect();
  });

  testWidgets('disconnect stops the renderer and dismisses the panel',
      (tester) async {
    final cast = await connectService();
    final stopGate = Completer<void>();
    client.stopGate = stopGate;
    await openPanel(tester, cast);

    await tester.tap(find.byTooltip('断开投屏'));
    await tester.pump();
    // While Stop is in flight the button shows progress and is blocked.
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    stopGate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(client.calls, contains('stop'));
    expect(cast.status, CastStatus.idle);
    expect(find.text('红果鉴虚拟电视'), findsNothing);
  });

  testWidgets('surfaces poll errors with a disconnect action',
      (tester) async {
    final cast = await connectService(maxPollFailures: 1);
    await openPanel(tester, cast);

    client.failure = 'timeout';
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();

    expect(cast.status, CastStatus.error);
    expect(find.text('与投屏设备的连接已中断'), findsOneWidget);
    // Transport controls are disabled while the session is errored.
    expect(find.text('--:--'), findsNWidgets(2));
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.skip_next_rounded),
          )
          .onPressed,
      isNull,
    );

    await tester.tap(find.text('断开投屏'));
    await tester.pump();
    expect(cast.status, CastStatus.idle);
  });

  testWidgets('resume switch is off by default and persists the toggle',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    final tileFinder = find.widgetWithText(SwitchListTile, '断开后本机续播');
    expect(tester.widget<SwitchListTile>(tileFinder).value, isFalse);
    expect(store.castResumeOnDisconnect, isFalse);

    // The sheet scrolls on the default test surface; bring the tile into the
    // viewport before reading it. Use explicit pumps: the connected
    // CastService runs a periodic poll timer that never settles.
    await tester.ensureVisible(find.text('断开后本机续播'));
    await tester.pump();

    // The toggle writes through the store's real-async write queue; the
    // store was created outside the widget tester's fake-async zone, so drive
    // the callback from a real event loop, then pump to rebuild the
    // ListenableBuilder-backed tile.
    final onChanged = tester.widget<SwitchListTile>(tileFinder).onChanged!;
    await tester.runAsync(() async {
      onChanged(true);
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pump();

    expect(store.castResumeOnDisconnect, isTrue);
    expect(
      tester
          .widget<SwitchListTile>(
            find.widgetWithText(SwitchListTile, '断开后本机续播'),
          )
          .value,
      isTrue,
    );

    await cast.disconnect();
  });

  testWidgets('disconnect forwards the renderer outcome to the player page',
      (tester) async {
    final cast = await connectService();
    await openPanel(tester, cast);

    await tester.tap(find.byTooltip('断开投屏'));
    await tester.pumpAndSettle();

    expect(cast.status, CastStatus.idle);
    expect(outcomes, hasLength(1));
    expect(outcomes.single.episodeIndex, 0);
    expect(outcomes.single.position, const Duration(seconds: 12));
    expect(outcomes.single.duration, const Duration(minutes: 3));
  });

  group('resumeLocalPlaybackAfterCast preference gate', () {
    test('does not touch the local player while the preference is off',
        () async {
      final (session, player) = await openLocalSession();
      session.pauseForCasting();
      await pumpEventQueue();
      expect(player.state.playing, isFalse);

      await resumeLocalPlaybackAfterCast(
        store: store,
        session: session,
        outcome: const CastDisconnectOutcome(
          episodeIndex: 0,
          position: Duration(seconds: 42),
        ),
      );
      await pumpEventQueue();

      expect(player.seeks, isEmpty);
      expect(player.state.playing, isFalse);
    });

    test('seeks to the TV position and resumes when enabled', () async {
      final (session, player) = await openLocalSession();
      session.pauseForCasting();
      await pumpEventQueue();
      await store.setCastResumeOnDisconnect(true);

      await resumeLocalPlaybackAfterCast(
        store: store,
        session: session,
        outcome: const CastDisconnectOutcome(
          episodeIndex: 0,
          position: Duration(seconds: 42),
        ),
      );
      await pumpEventQueue();

      expect(player.seeks, contains(const Duration(seconds: 42)));
      expect(player.state.playing, isTrue);
    });
  });
}
