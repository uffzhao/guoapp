import 'dart:async';
import 'dart:io';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_dlna_client.dart';
import 'package:duanju_app/cast/cast_error_mapper.dart';
import 'package:duanju_app/cast/cast_lan_exit.dart';
import 'package:duanju_app/cast/cast_playback_context.dart';
import 'package:duanju_app/cast/cast_service.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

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

class _FakeClient extends DlnaClient {
  _FakeClient(super.device) : super(transport: _NoopTransport());

  final List<String> calls = <String>[];
  PositionInfo positionInfo = const PositionInfo(
    position: Duration(seconds: 12),
    duration: Duration(minutes: 3),
  );
  DlnaTransportState transport = DlnaTransportState.playing;
  int volumeValue = 42;
  Object? failure;
  Set<String>? onFailOnly;
  Completer<void>? setUriGate;
  Completer<void>? playGate;
  bool closed = false;

  void script({
    Duration position = const Duration(seconds: 12),
    Duration? duration = const Duration(minutes: 3),
    DlnaTransportState state = DlnaTransportState.playing,
    int volume = 42,
  }) {
    positionInfo = PositionInfo(position: position, duration: duration);
    transport = state;
    volumeValue = volume;
  }

  void _maybeFail(String action) {
    if (failure != null && (onFailOnly == null || onFailOnly!.contains(action))) {
      throw DlnaControlException('$failure');
    }
  }

  @override
  Future<void> setUri(String uri, {String title = ''}) async {
    calls.add('setUri:$uri#$title');
    final gate = setUriGate;
    if (gate != null) await gate.future;
    _maybeFail('setUri');
  }

  @override
  Future<void> play() async {
    calls.add('play');
    final gate = playGate;
    if (gate != null) await gate.future;
    _maybeFail('play');
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    _maybeFail('pause');
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    _maybeFail('stop');
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add('seek:${position.inSeconds}');
    _maybeFail('seek');
  }

  @override
  Future<PositionInfo> getPositionInfo() async {
    calls.add('position');
    _maybeFail('position');
    return positionInfo;
  }

  @override
  Future<DlnaTransportState> getTransportInfo() async {
    calls.add('transport');
    _maybeFail('transport');
    return transport;
  }

  @override
  Future<void> setVolume(int volume) async {
    calls.add('setVolume:$volume');
    _maybeFail('setVolume');
  }

  @override
  Future<int> getVolume() async {
    calls.add('getVolume');
    _maybeFail('getVolume');
    return volumeValue;
  }

  @override
  void close() {
    closed = true;
    calls.add('close');
  }
}

class _CastRepository extends FakeRepository {
  final List<String> releases = <String>[];
  final List<int> resolveIndices = <int>[];
  Object? resolveFailure;
  Object? resolveError;
  Completer<void>? resolveGate;
  bool resolveFallback = false;
  int plans = 0;

  // Token-gated LAN exit recording.
  int lanPort = 53120;
  String lanHost = '192.168.1.5';
  Object? lanStartError;
  Object? lanOpenError;
  Completer<void>? lanOpenGate;
  int lanStartCount = 0;
  int lanStopCount = 0;
  final List<String> lanOpenedTargets = <String>[];
  final List<String> lanReleasedTokens = <String>[];
  int _grants = 0;

  @override
  Future<CastLanEndpoint> castLanStart() async {
    if (lanStartError != null) throw lanStartError!;
    lanStartCount++;
    return CastLanEndpoint(
      port: lanPort,
      addresses: [lanHost],
      url: 'http://$lanHost:$lanPort',
    );
  }

  @override
  Future<void> castLanStop() async {
    lanStopCount++;
  }

  @override
  Future<CastLanGrant> castLanOpen(String targetUrl) async {
    if (lanOpenError != null) throw lanOpenError!;
    lanOpenedTargets.add(targetUrl);
    _grants++;
    final grant = CastLanGrant(
      url: 'http://$lanHost:$lanPort/cast/token$_grants/media.mp4',
      token: 'token$_grants',
    );
    final gate = lanOpenGate;
    if (gate != null) await gate.future;
    return grant;
  }

  @override
  Future<void> castLanRelease(String castToken) async {
    lanReleasedTokens.add(castToken);
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    resolveIndices.add(episode.number);
    final gate = resolveGate;
    if (gate != null) await gate.future;
    if (resolveError != null) throw resolveError!;
    if (resolveFailure != null) throw AppFailure('$resolveFailure');
    plans++;
    return PlaybackPlan(
      url: 'http://127.0.0.1:9/cast-$plans.mp4',
      session: 'cast-session-$plans',
      // Non-empty key models a Go session that fell back to encrypted
      // passthrough (AVPlayer cannot decode it, libmpv uses the key).
      decryptionKey: resolveFallback ? '11223344' : '',
    );
  }

  @override
  Future<void> release(String session) async {
    releases.add(session);
  }
}

class _FakeContextStore implements CastContextStore {
  final List<CastPlaybackContext> saved = <CastPlaybackContext>[];
  CastPlaybackContext? loaded;
  int clears = 0;

  @override
  Future<void> save(CastPlaybackContext context) async {
    saved.add(context);
  }

  @override
  CastPlaybackContext? load() => loaded;

  @override
  Future<void> clear() async {
    clears++;
  }
}

CastDevice _tvDevice({String udn = 'uuid:tv-1'}) => CastDevice(
      usn: '$udn::urn:schemas-upnp-org:device:MediaRenderer:1',
      udn: udn,
      friendlyName: '红果鉴虚拟电视',
      location: Uri.parse('http://127.0.0.1:18080/description.xml'),
      baseUrl: Uri.parse('http://127.0.0.1:18080'),
      avTransportControlUrl:
          Uri.parse('http://127.0.0.1:18080/control/avtransport'),
      renderingControlUrl:
          Uri.parse('http://127.0.0.1:18080/control/rendering'),
    );

CastDevice _lanDevice({String udn = 'uuid:real-tv'}) => CastDevice(
      usn: '$udn::urn:schemas-upnp-org:device:MediaRenderer:1',
      udn: udn,
      friendlyName: '客厅电视',
      location: Uri.parse('http://192.168.1.20:18080/description.xml'),
      baseUrl: Uri.parse('http://192.168.1.20:18080'),
      avTransportControlUrl:
          Uri.parse('http://192.168.1.20:18080/control/avtransport'),
      renderingControlUrl:
          Uri.parse('http://192.168.1.20:18080/control/rendering'),
    );

/// Pumps the real event loop until [condition] holds, so a test can preempt
/// a connect/next call while it is parked on an injected Completer gate.
Future<void> waitUntil(bool Function() condition) async {
  await Future.doWhile(() async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    return !condition();
  });
}

void main() {
  late _IdleSsdp ssdp;
  late CastDiscovery discovery;
  late _CastRepository repository;
  late DramaDetail detail;
  late List<_FakeClient> clients;
  _FakeClient? nextClient;
  _FakeClient? activeClient;

  CastService build({
    Duration pollInterval = const Duration(milliseconds: 60),
    int maxPollFailures = 3,
    CastContextStore? contextStore,
  }) {
    final service = CastService(
      repository: repository,
      discovery: discovery,
      pollInterval: pollInterval,
      maxPollFailures: maxPollFailures,
      contextStore: contextStore,
      clientFactory: (device) {
        final fake = nextClient ??= _FakeClient(device);
        activeClient = fake;
        clients.add(fake);
        return fake;
      },
    );
    addTearDown(service.dispose);
    return service;
  }

  PlaybackPlan plan({
    String session = 'local-session',
    String url = 'http://127.0.0.1:9/local.mp4',
    String decryptionKey = '',
  }) =>
      PlaybackPlan(
        url: url,
        session: session,
        decryptionKey: decryptionKey,
      );

  Future<bool> connect(
    CastService service, {
    CastDevice? device,
    PlaybackPlan? withPlan,
    int index = 0,
  }) =>
      service.connect(
        device: device ?? _tvDevice(),
        plan: withPlan ?? plan(),
        drama: detail.drama,
        episodes: detail.episodes,
        index: index,
      );

  setUp(() {
    ssdp = _IdleSsdp();
    discovery = CastDiscovery(
      ssdp: ssdp,
      fetchDescription: (_) async => '',
      scanDuration: const Duration(milliseconds: 80),
    );
    detail = dramaDetail(drama('d1', title: '测试短剧'), count: 3);
    repository = _CastRepository();
    clients = [];
    nextClient = null;
    activeClient = null;
  });

  group('discovery', () {
    test('starts idle and forwards the scanning lifecycle', () async {
      final service = build();
      expect(service.status, CastStatus.idle);
      expect(service.scanning, isFalse);
      expect(service.devices, isEmpty);

      final done = service.startScan();
      expect(service.scanning, isTrue);
      expect(service.status, CastStatus.scanning);
      await done;
      expect(service.scanning, isFalse);
      expect(service.status, CastStatus.idle);
    });

    test('stopScan and rescan delegate to discovery', () async {
      final service = build();
      unawaited(service.startScan());
      await service.stopScan();
      expect(service.scanning, isFalse);

      final again = service.rescan();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(service.scanning, isTrue);
      await again;
      expect(service.scanning, isFalse);
    });

    test('starting a scan clears a previous error', () async {
      final service = build();
      await connect(service, withPlan: plan(url: ''));
      expect(service.status, CastStatus.error);

      final done = service.startScan();
      expect(service.errorMessage, isNull);
      expect(service.status, CastStatus.scanning);
      await done;
    });
  });

  group('connect', () {
    test('sends SetAVTransportURI then Play and polls renderer state',
        () async {
      final service = build();
      final initial = plan();
      final connected = await connect(service, withPlan: initial);

      expect(connected, isTrue);
      expect(service.status, CastStatus.connected);
      expect(service.isConnected, isTrue);
      expect(service.currentUrl, initial.url);
      expect(service.device!.friendlyName, '红果鉴虚拟电视');
      expect(service.episodeIndex, 0);
      expect(service.episodeTitle, '第1集');
      expect(service.hasNext, isTrue);
      expect(
        activeClient!.calls.first,
        'setUri:http://127.0.0.1:9/local.mp4#第1集',
      );
      expect(activeClient!.calls.indexOf('play'), greaterThan(0));
      // Immediate poll after connect.
      expect(service.position, const Duration(seconds: 12));
      expect(service.duration, const Duration(minutes: 3));
      expect(service.transportState, DlnaTransportState.playing);
      expect(service.isPlaying, isTrue);
      expect(service.volume, 42);
    });

    test('reuses an existing connection to the same device', () async {
      final service = build();
      await connect(service);
      final again = await connect(service);

      expect(again, isTrue);
      expect(clients, hasLength(1));
      expect(
        activeClient!.calls.where((c) => c.startsWith('setUri')),
        hasLength(1),
      );
    });

    test('an empty playback url surfaces an error without touching SOAP',
        () async {
      final service = build();
      final connected = await connect(service, withPlan: plan(url: ''));

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
      expect(clients, isEmpty);
    });

    test('a SetAVTransportURI failure moves to error state', () async {
      final failing = _FakeClient(_tvDevice())..failure = 'offline';
      nextClient = failing;
      final service = build();

      final connected = await connect(service);

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.position, Duration.zero);
      expect(failing.calls, isNot(contains('play')));
    });

    test('a Play failure moves to error state', () async {
      final failing = _FakeClient(_tvDevice())
        ..failure = 'offline'
        ..onFailOnly = {'play'};
      nextClient = failing;
      final service = build();

      final connected = await connect(service);

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(failing.calls, contains('setUri:${plan().url}#第1集'));
      expect(failing.calls, contains('play'));
    });

    test('disconnect during a pending connect discards the stale attempt',
        () async {
      final racing = _FakeClient(_tvDevice());
      racing.setUriGate = Completer<void>();
      nextClient = racing;
      final service = build();

      final pending = connect(service);
      await Future<void>.delayed(Duration.zero);
      expect(service.status, CastStatus.connecting);

      await service.disconnect();
      racing.setUriGate!.complete();
      expect(await pending, isFalse);
      expect(racing.calls, contains('stop'));
      expect(racing.calls, isNot(contains('play')));
      expect(service.status, CastStatus.idle);
    });

    test('switching to another renderer stops the previous one', () async {
      final service = build();
      await connect(service, device: _tvDevice(udn: 'uuid:a'));
      final first = activeClient!;

      nextClient = _FakeClient(_tvDevice(udn: 'uuid:b'));
      await connect(service, device: _tvDevice(udn: 'uuid:b'));

      expect(first.calls, contains('stop'));
      expect(first.closed, isTrue);
      expect(service.device!.udn, 'uuid:b');
      expect(service.status, CastStatus.connected);
    });
  });

  group('encrypted session cast guard', () {
    test('borrows the local session without resolving when it serves plaintext',
        () async {
      final service = build();
      final connected = await connect(service, withPlan: plan());

      expect(connected, isTrue);
      expect(repository.resolveIndices, isEmpty);
      expect(
        activeClient!.calls.first,
        'setUri:http://127.0.0.1:9/local.mp4#第1集',
      );
    });

    test('re-resolves a fresh session when the local one fell back to '
        'encrypted passthrough and casts the plaintext plan', () async {
      final service = build();
      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isTrue);
      expect(repository.resolveIndices, [1]);
      expect(service.currentUrl, 'http://127.0.0.1:9/cast-1.mp4');
      expect(
        activeClient!.calls.first,
        'setUri:http://127.0.0.1:9/cast-1.mp4#第1集',
      );
      // Re-resolved plan is cast-owned: released on disconnect; the
      // borrowed local session is never touched.
      await service.disconnect();
      expect(repository.releases, ['cast-session-1']);
    });

    test('fails without touching the renderer when the fresh session is '
        'still encrypted, and releases it', () async {
      repository.resolveFallback = true;
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
      expect(clients, isEmpty);
      expect(repository.releases, ['cast-session-1']);
    });

    test('surfaces the resolve failure for an encrypted local session',
        () async {
      repository.resolveFailure = 'network';
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
      expect(clients, isEmpty);
    });

    test('disconnect during the fallback re-resolve releases the late plan',
        () async {
      repository.resolveGate = Completer<void>();
      final service = build();

      final pending = connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );
      await Future<void>.delayed(Duration.zero);
      await service.disconnect();
      repository.resolveGate!.complete();

      expect(await pending, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(repository.releases, contains('cast-session-1'));
      expect(service.status, CastStatus.idle);
    });
  });

  group('cast resolve error normalisation', () {
    test('connect maps a canceled resolve to the Chinese network message',
        () async {
      repository.resolveError = AppFailure('context canceled');
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, castNetworkInterruptedMessage);
      expect(service.errorMessage, isNot(contains('context')));
      expect(clients, isEmpty);
    });

    test('connect maps a resolve timeout to the Chinese network message',
        () async {
      repository.resolveError = TimeoutException('resolve timed out');
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.errorMessage, castNetworkInterruptedMessage);
    });

    test('connect maps an unknown raw English failure to the local fallback',
        () async {
      repository.resolveError = AppFailure('boom: socket reset by peer');
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.errorMessage, '无法获取投屏播放地址');
      expect(service.errorMessage, isNot(contains('boom')));
    });

    test('connect keeps a curated Chinese AppFailure message', () async {
      repository.resolveError = AppFailure('当前用户仅支持在线观看');
      final service = build();

      final connected = await connect(
        service,
        withPlan: plan(decryptionKey: 'aabbccdd'),
      );

      expect(connected, isFalse);
      expect(service.errorMessage, '当前用户仅支持在线观看');
    });

    test('next maps a deadline resolve to the Chinese network message',
        () async {
      final service = build();
      await connect(service);
      repository.resolveError = AppFailure('context deadline exceeded');

      final advanced = await service.next();

      expect(advanced, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, castNetworkInterruptedMessage);
      expect(service.errorMessage, isNot(contains('deadline')));
    });

    test('next maps an unknown raw English failure to its local fallback',
        () async {
      final service = build();
      await connect(service);
      repository.resolveError = AppFailure('upstream 502 bad gateway');

      expect(await service.next(), isFalse);
      expect(service.errorMessage, '无法获取下一集播放地址');
    });
  });

  group('polling', () {
    test('refreshes position, state and volume on the poll interval', () async {
      final service = build(pollInterval: const Duration(milliseconds: 40));
      await connect(service);
      activeClient!.script(
        position: const Duration(seconds: 30),
        state: DlnaTransportState.paused,
        volume: 18,
      );
      await Future<void>.delayed(const Duration(milliseconds: 130));

      expect(service.position, const Duration(seconds: 30));
      expect(service.transportState, DlnaTransportState.paused);
      expect(service.isPlaying, isFalse);
      expect(service.volume, 18);
      expect(
        activeClient!.calls.where((c) => c == 'position').length,
        greaterThan(1),
      );
    });

    test('tolerates isolated poll failures but errors after the threshold',
        () async {
      final service = build(
        pollInterval: const Duration(milliseconds: 40),
        maxPollFailures: 2,
      );
      await connect(service);

      // A single failed tick followed by recovery keeps the session alive.
      activeClient!.failure = 'timeout';
      await Future<void>.delayed(const Duration(milliseconds: 55));
      activeClient!.failure = null;
      activeClient!.script(position: const Duration(seconds: 25));
      await Future<void>.delayed(const Duration(milliseconds: 130));
      expect(service.status, CastStatus.connected);
      expect(service.position, const Duration(seconds: 25));

      // Sustained failures cross the threshold and surface an error.
      activeClient!.failure = 'timeout';
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
    });
  });

  group('transport controls', () {
    test('play, pause and toggle follow the renderer state', () async {
      final service = build();
      await connect(service);
      activeClient!.transport = DlnaTransportState.playing;

      await service.pause();
      expect(activeClient!.calls.last, 'pause');

      activeClient!.transport = DlnaTransportState.paused;
      await service.toggle();
      expect(activeClient!.calls.last, 'play');

      activeClient!.transport = DlnaTransportState.playing;
      await service.toggle();
      expect(activeClient!.calls.last, 'pause');

      await service.play();
      expect(activeClient!.calls.last, 'play');
    });

    test('seek sends REL_TIME and updates the position optimistically',
        () async {
      final service = build();
      await connect(service);
      await service.seek(const Duration(seconds: 95));

      expect(activeClient!.calls, contains('seek:95'));
      expect(service.position, const Duration(seconds: 95));
    });

    test('setVolume clamps and applies optimistically before readback',
        () async {
      final service = build();
      await connect(service);
      await service.setVolume(140);
      await service.setVolume(-5);

      expect(activeClient!.calls, contains('setVolume:100'));
      expect(activeClient!.calls, contains('setVolume:0'));
      expect(service.volume, 0);
    });

    test('a control failure puts the session into error state', () async {
      final service = build();
      await connect(service);
      activeClient!.failure = 'device gone';
      await service.pause();

      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
    });

    test('toggle, seek and volume failures each surface an error', () async {
      for (final failingAction in ['transport', 'seek', 'setVolume']) {
        final fake = _FakeClient(_tvDevice())
          ..failure = 'fail'
          ..onFailOnly = {failingAction};
        nextClient = fake;
        final service = build();
        await connect(service);
        expect(service.status, CastStatus.connected);

        if (failingAction == 'transport') {
          await service.toggle();
        } else if (failingAction == 'seek') {
          await service.seek(const Duration(seconds: 10));
        } else {
          await service.setVolume(30);
        }
        expect(
          service.status,
          CastStatus.error,
          reason: 'failing action $failingAction',
        );
        service.dispose();
      }
    });

    test('controls are ignored while not connected', () async {
      final service = build();
      await service.pause();
      await service.play();
      await service.seek(const Duration(seconds: 1));
      await service.setVolume(10);
      expect(clients, isEmpty);
      expect(service.status, CastStatus.idle);
    });
  });

  group('next episode', () {
    test('resolves the next episode, swaps URI and releases cast-owned plans',
        () async {
      final service = build();
      await connect(service);
      // The borrowed local session is never released by casting.
      expect(repository.releases, isEmpty);

      final advanced = await service.next();

      expect(advanced, isTrue);
      expect(repository.resolveIndices, [2]);
      expect(service.episodeIndex, 1);
      expect(service.episodeTitle, '第2集');
      expect(service.position, Duration.zero);
      expect(
        activeClient!.calls,
        contains('setUri:http://127.0.0.1:9/cast-1.mp4#第2集'),
      );
      // Borrowed initial session stays unreleased.
      expect(repository.releases, isEmpty);

      activeClient!.calls.clear();
      await service.next();
      expect(repository.resolveIndices, [2, 3]);
      expect(service.hasNext, isFalse);
      // Previous cast-owned session is released after the swap.
      expect(repository.releases, ['cast-session-1']);
    });

    test('is disabled on the final episode', () async {
      final service = build();
      await connect(service, index: 2);
      expect(service.hasNext, isFalse);

      expect(await service.next(), isFalse);
      expect(repository.resolveIndices, isEmpty);
    });

    test('surfaces an error when the next plan cannot be resolved', () async {
      final service = build();
      await connect(service);
      repository.resolveFailure = 'network';

      expect(await service.next(), isFalse);
      expect(service.status, CastStatus.error);
      expect(activeClient!.calls.where((c) => c.startsWith('setUri')),
          hasLength(1));
    });

    test('does not switch to a next episode served as encrypted passthrough',
        () async {
      final service = build();
      await connect(service);
      repository.resolveFallback = true;

      final advanced = await service.next();

      expect(advanced, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.episodeIndex, 0);
      expect(service.currentUrl, 'http://127.0.0.1:9/local.mp4');
      // Renderer keeps the current episode; the unusable plan is released.
      expect(
        activeClient!.calls.where((c) => c.startsWith('setUri')),
        hasLength(1),
      );
      expect(repository.releases, ['cast-session-1']);
    });

    test('releases the freshly resolved plan if SetAVTransportURI fails',
        () async {
      final service = build();
      await connect(service);
      final gate = Completer<void>();
      activeClient!.setUriGate = gate;

      final advanced = service.next();
      await Future<void>.delayed(Duration.zero);
      activeClient!.failure = 'offline';
      gate.complete();

      expect(await advanced, isFalse);
      expect(service.status, CastStatus.error);
      expect(repository.releases, ['cast-session-1']);
    });

    test('disconnect while resolving next releases the late plan', () async {
      final service = build();
      await connect(service);
      final resolveGate = Completer<void>();
      repository.resolveGate = resolveGate;

      final pending = service.next();
      await Future<void>.delayed(Duration.zero);
      await service.disconnect();
      resolveGate.complete();
      expect(await pending, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(repository.releases, contains('cast-session-1'));
      expect(service.status, CastStatus.idle);
    });

    test('disconnect between setUri and play releases the new plan', () async {
      final service = build();
      await connect(service);
      final gate = Completer<void>();
      activeClient!.setUriGate = gate;

      final pending = service.next();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await service.disconnect();
      gate.complete();

      expect(await pending, isFalse);
      expect(repository.releases, contains('cast-session-1'));
      expect(service.status, CastStatus.idle);
    });

    test('disconnect during play releases the new plan', () async {
      final service = build();
      await connect(service);
      final gate = Completer<void>();
      activeClient!.playGate = gate;

      final pending = service.next();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(activeClient!.calls.any((c) => c.startsWith('setUri:')), isTrue);
      await service.disconnect();
      gate.complete();

      expect(await pending, isFalse);
      expect(repository.releases, contains('cast-session-1'));
      expect(service.status, CastStatus.idle);
    });
  });

  group('disconnect', () {
    test('sends stop, releases cast sessions and returns to idle', () async {
      final service = build();
      await connect(service);
      await service.next();
      expect(service.status, CastStatus.connected);

      await service.disconnect();

      expect(activeClient!.calls, contains('stop'));
      expect(activeClient!.closed, isTrue);
      expect(repository.releases, ['cast-session-1']);
      expect(service.status, CastStatus.idle);
      expect(service.device, isNull);
      expect(service.isPlaying, isFalse);
    });

    test('a renderer stop failure still releases and resets', () async {
      final service = build();
      await connect(service);
      activeClient!.failure = 'offline';

      await service.disconnect();

      expect(service.status, CastStatus.idle);
      expect(repository.releases, isEmpty); // only borrowed session existed
      expect(activeClient!.closed, isTrue);
    });

    test('disconnect before connecting is a safe no-op', () async {
      final service = build();
      await service.disconnect();
      expect(service.status, CastStatus.idle);
      expect(clients, isEmpty);
    });

    test('disconnect returns the last renderer snapshot for local resume',
        () async {
      final service = build();
      await connect(service);
      // connect() runs an immediate poll, so the fake 12s position is known.
      expect(service.position, const Duration(seconds: 12));

      final outcome = await service.disconnect();

      expect(outcome, isNotNull);
      expect(outcome!.episodeIndex, 0);
      expect(outcome.position, const Duration(seconds: 12));
      expect(outcome.duration, const Duration(minutes: 3));
      // The snapshot is captured before teardown clears service state.
      expect(service.status, CastStatus.idle);
      expect(service.position, Duration.zero);
    });

    test('disconnect after an episode switch reports the switched index',
        () async {
      final service = build();
      await connect(service);
      expect(await service.next(), isTrue);
      // next() refreshes state through an unawaited poll; let it land.
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final outcome = await service.disconnect();

      expect(outcome, isNotNull);
      expect(outcome!.episodeIndex, 1);
      expect(outcome.position, const Duration(seconds: 12));
    });

    test('idle disconnect returns no resume outcome', () async {
      final service = build();
      expect(await service.disconnect(), isNull);
    });

    test('disconnect during a pending connect returns no resume outcome',
        () async {
      final racing = _FakeClient(_tvDevice());
      racing.setUriGate = Completer<void>();
      nextClient = racing;
      final service = build();

      final pending = connect(service);
      await Future<void>.delayed(Duration.zero);
      expect(service.status, CastStatus.connecting);

      expect(await service.disconnect(), isNull);
      racing.setUriGate!.complete();
      expect(await pending, isFalse);
    });
  });

  group('lifecycle', () {
    test('dispose stops the renderer and releases owned sessions', () async {
      late CastService service;
      service = build();
      await connect(service);
      await service.next();

      service.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(activeClient!.calls, contains('stop'));
      expect(activeClient!.closed, isTrue);
      expect(repository.releases, ['cast-session-1']);
    });
  });

  group('production defaults', () {
    test('scan with real loopback IO and a refused renderer connect errors',
        () async {
      // No injected discovery/client factory: exercises CastDiscovery() and
      // the default DlnaClient factory against real loopback sockets.
      final service = CastService(repository: repository);
      addTearDown(service.dispose);

      unawaited(service.startScan());
      expect(service.scanning, isTrue);
      await service.stopScan();
      expect(service.scanning, isFalse);

      // Reserve a loopback port and release it so the renderer is guaranteed
      // refused: a fixed 18080 would collide with the gitignored Mac fake TV
      // harness and make the "refused" assertion environment-dependent.
      final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close(force: true);
      final deadDevice = CastDevice(
        usn: 'uuid:dead::urn:schemas-upnp-org:device:MediaRenderer:1',
        udn: 'uuid:dead',
        friendlyName: '离线电视',
        location: Uri.parse('http://127.0.0.1:$deadPort/description.xml'),
        baseUrl: Uri.parse('http://127.0.0.1:$deadPort'),
        avTransportControlUrl:
            Uri.parse('http://127.0.0.1:$deadPort/control/avtransport'),
        renderingControlUrl:
            Uri.parse('http://127.0.0.1:$deadPort/control/rendering'),
      );

      final connected = await connect(service, device: deadDevice);
      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, isNotEmpty);
    });
  });

  group('lan exit casting', () {
    test('connect to a LAN renderer hands a token grant URL to the TV',
        () async {
      final service = build();

      final connected = await connect(service, device: _lanDevice());

      expect(connected, isTrue);
      expect(service.lanMode, isTrue);
      expect(service.lanEndpoint?.port, 53120);
      expect(repository.lanStartCount, 1);
      expect(repository.lanOpenedTargets, [
        'http://127.0.0.1:9/local.mp4',
      ]);
      expect(
        activeClient!.calls.first,
        'setUri:http://192.168.1.5:53120/cast/token1/media.mp4#第1集',
      );
      // The service keeps tracking the loopback source plan, not the grant.
      expect(service.currentUrl, 'http://127.0.0.1:9/local.mp4');

      await service.disconnect();
      expect(repository.lanReleasedTokens, ['token1']);
      expect(repository.lanStopCount, 1);
      expect(service.lanMode, isFalse);
      expect(service.lanEndpoint, isNull);
    });

    test('loopback casting never opens the LAN exit', () async {
      final service = build();

      await connect(service);
      await service.disconnect();

      expect(service.lanMode, isFalse);
      expect(repository.lanStartCount, 0);
      expect(repository.lanOpenedTargets, isEmpty);
      expect(repository.lanReleasedTokens, isEmpty);
      expect(repository.lanStopCount, 0);
    });

    test('encrypted borrowed plan is re-resolved plaintext before the grant',
        () async {
      final service = build();

      final connected = await connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );

      expect(connected, isTrue);
      expect(
        repository.lanOpenedTargets.single,
        'http://127.0.0.1:9/cast-1.mp4',
      );
      expect(
        activeClient!.calls.first,
        'setUri:http://192.168.1.5:53120/cast/token1/media.mp4#第1集',
      );

      await service.disconnect();
      expect(repository.lanReleasedTokens, ['token1']);
      expect(repository.releases, contains('cast-session-1'));
    });

    test('next episode swaps grants and keeps the borrowed session alive',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());

      final ok = await service.next();

      expect(ok, isTrue);
      expect(repository.lanOpenedTargets, [
        'http://127.0.0.1:9/local.mp4',
        'http://127.0.0.1:9/cast-1.mp4',
      ]);
      expect(
        activeClient!.calls,
        contains(
          'setUri:http://192.168.1.5:53120/cast/token2/media.mp4#第2集',
        ),
      );
      expect(repository.lanReleasedTokens, ['token1']);
      // The borrowed local session belongs to PlaybackSession and survives.
      expect(repository.releases, isNot(contains('local-session')));

      await service.disconnect();
      expect(repository.lanReleasedTokens.last, 'token2');
      expect(repository.releases, contains('cast-session-1'));
    });

    test('grant failure while switching episode keeps the current cast alive',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      repository.lanOpenError = AppFailure('无法生成投屏访问凭证');

      final ok = await service.next();

      expect(ok, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '无法生成投屏访问凭证');
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanReleasedTokens, isEmpty);
      expect(repository.lanStopCount, 0);
      expect(
        activeClient!.calls.where((c) => c.startsWith('setUri')),
        hasLength(1),
      );
    });

    test('a SetAVTransportURI failure revokes the grant and stops the exit',
        () async {
      final failing = _FakeClient(_lanDevice())..failure = 'offline';
      nextClient = failing;
      final service = build();

      final connected = await connect(service, device: _lanDevice());

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(repository.lanReleasedTokens, ['token1']);
      expect(repository.lanStopCount, 1);
      expect(failing.closed, isTrue);
    });

    test('castLanStart failure normalises the error and never opens a grant',
        () async {
      repository.lanStartError = AppFailure('context canceled');
      final service = build();

      final connected = await connect(service, device: _lanDevice());

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, castNetworkInterruptedMessage);
      expect(repository.lanOpenedTargets, isEmpty);
      expect(repository.lanStopCount, 0);
      expect(clients, isEmpty);
    });

    test('castLanOpen failure stops the exit and reports the cause', () async {
      repository.lanOpenError = AppFailure('无法生成投屏访问凭证');
      final service = build();

      final connected = await connect(service, device: _lanDevice());

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '无法生成投屏访问凭证');
      expect(repository.lanStopCount, 1);
      expect(clients, isEmpty);
    });

    test('disconnect during a pending connect revokes the grant once',
        () async {
      final pending = _FakeClient(_lanDevice());
      final gate = Completer<void>();
      pending.setUriGate = gate;
      nextClient = pending;
      final service = build();

      final connected = connect(service, device: _lanDevice());
      await Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 2));
        return !pending.calls.any((c) => c.startsWith('setUri'));
      });
      await service.disconnect();
      gate.complete();

      await expectLater(connected, completion(isFalse));
      expect(
        repository.lanReleasedTokens.where((t) => t == 'token1'),
        hasLength(1),
      );
      expect(repository.lanStopCount, 1);
      expect(service.status, CastStatus.idle);
    });

    test('switching from LAN back to loopback stops the exit and casts direct',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      expect(service.lanMode, isTrue);

      nextClient = null;
      await connect(service, device: _tvDevice());

      expect(repository.lanStopCount, 1);
      expect(service.lanMode, isFalse);
      expect(
        activeClient!.calls.lastWhere((c) => c.startsWith('setUri')),
        'setUri:http://127.0.0.1:9/local.mp4#第1集',
      );
    });

    test('dispose revokes the grant and stops the LAN exit', () async {
      final service = build();
      await connect(service, device: _lanDevice());

      service.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(repository.lanReleasedTokens, ['token1']);
      expect(repository.lanStopCount, 1);
    });

    // Failure and preemption cleanup: every aborted LAN connect/next must
    // revoke the minted grant, release cast-owned Go sessions and close the
    // 0.0.0.0 listener so the real-TV path never leaks resources.

    test('uncastable encrypted plan stops the exit without minting a grant',
        () async {
      repository.resolveFallback = true;
      final service = build();

      final connected = await connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '当前集暂不支持投屏，请稍后重试或换一集');
      expect(repository.lanStartCount, 1);
      expect(repository.lanOpenedTargets, isEmpty);
      expect(repository.lanReleasedTokens, isEmpty);
      expect(repository.lanStopCount, 1);
      expect(repository.releases, contains('cast-session-1'));
      expect(clients, isEmpty);
    });

    test('grant failure on a cast-owned re-resolve releases the plan and exit',
        () async {
      repository.lanOpenError = AppFailure('无法生成投屏访问凭证');
      final service = build();

      final connected = await connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '无法生成投屏访问凭证');
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanStopCount, 1);
      expect(clients, isEmpty);
    });

    test('disconnect while a grant is pending revokes the token and the plan',
        () async {
      final gate = Completer<void>();
      repository.lanOpenGate = gate;
      final service = build();

      final connected = connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );
      await waitUntil(() => repository.lanOpenedTargets.isNotEmpty);
      await service.disconnect();
      gate.complete();

      await expectLater(connected, completion(isFalse));
      expect(repository.lanReleasedTokens, contains('token1'));
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanStopCount, 1);
    });

    test('disconnect while setUri is pending releases the cast-owned plan',
        () async {
      final pending = _FakeClient(_lanDevice());
      final gate = Completer<void>();
      pending.setUriGate = gate;
      nextClient = pending;
      final service = build();

      final connected = connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );
      await waitUntil(
        () => pending.calls.any((call) => call.startsWith('setUri')),
      );
      await service.disconnect();
      gate.complete();

      await expectLater(connected, completion(isFalse));
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanReleasedTokens, contains('token1'));
    });

    test('disconnect while play is pending releases the cast-owned plan',
        () async {
      final pending = _FakeClient(_lanDevice());
      final gate = Completer<void>();
      pending.playGate = gate;
      nextClient = pending;
      final service = build();

      final connected = connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );
      await waitUntil(() => pending.calls.contains('play'));
      await service.disconnect();
      gate.complete();

      await expectLater(connected, completion(isFalse));
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanReleasedTokens, contains('token1'));
    });

    test('renderer failure after re-resolve releases the cast-owned plan',
        () async {
      final failing = _FakeClient(_lanDevice())..failure = 'offline';
      nextClient = failing;
      final service = build();

      final connected = await connect(
        service,
        device: _lanDevice(),
        withPlan: plan(decryptionKey: 'aabbcc'),
      );

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '无法连接投屏设备');
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanReleasedTokens, ['token1']);
      expect(repository.lanStopCount, 1);
      expect(failing.closed, isTrue);
    });

    test('disconnect while a next-episode grant is pending revokes new token',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      final gate = Completer<void>();
      repository.lanOpenGate = gate;

      final switched = service.next();
      await waitUntil(() => repository.lanOpenedTargets.length == 2);
      await service.disconnect();
      gate.complete();

      await expectLater(switched, completion(isFalse));
      expect(repository.lanReleasedTokens, contains('token2'));
      expect(repository.releases, contains('cast-session-1'));
    });

    test('disconnect while next-episode setUri is pending revokes new grant',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      final client = activeClient!;
      final gate = Completer<void>();
      client.setUriGate = gate;

      final switched = service.next();
      await waitUntil(
        () => client.calls.where((call) => call.startsWith('setUri')).length ==
            2,
      );
      await service.disconnect();
      gate.complete();

      await expectLater(switched, completion(isFalse));
      expect(repository.lanReleasedTokens, contains('token2'));
      expect(repository.releases, contains('cast-session-1'));
    });

    test('disconnect while next-episode play is pending revokes new grant',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      final client = activeClient!;
      final gate = Completer<void>();
      client.playGate = gate;

      final switched = service.next();
      await waitUntil(
        () => client.calls.where((call) => call == 'play').length == 2,
      );
      await service.disconnect();
      gate.complete();

      await expectLater(switched, completion(isFalse));
      expect(repository.lanReleasedTokens, contains('token2'));
      expect(repository.releases, contains('cast-session-1'));
    });

    test('next-episode renderer failure revokes the new grant, keeps casting',
        () async {
      final service = build();
      await connect(service, device: _lanDevice());
      final client = activeClient!;
      client.failure = 'offline';
      client.onFailOnly = {'setUri'};

      final ok = await service.next();

      expect(ok, isFalse);
      expect(service.status, CastStatus.error);
      expect(service.errorMessage, '无法投放下一集');
      expect(repository.lanReleasedTokens, contains('token2'));
      expect(repository.lanReleasedTokens, isNot(contains('token1')));
      expect(repository.releases, contains('cast-session-1'));
      expect(repository.lanStopCount, 0);
      expect(service.lanMode, isTrue);
      expect(service.episodeIndex, 0);
    });
  });

  group('manual renderer', () {
    const lanLocation = 'http://192.168.1.30:9197/description.xml';

    String rendererXml() => '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>$mediaRendererDeviceType</deviceType>
<friendlyName>客厅电视</friendlyName><UDN>uuid:manual-tv</UDN>
<serviceList>
<service><serviceType>$avTransportServiceType</serviceType>
<controlURL>/control/avtransport</controlURL></service>
<service><serviceType>$renderingControlServiceType</serviceType>
<controlURL>/control/rendering</controlURL></service>
</serviceList></device></root>''';

    CastDiscovery discoveryWith(
      Future<String> Function(Uri location) fetch,
    ) =>
        CastDiscovery(
          ssdp: ssdp,
          fetchDescription: fetch,
          scanDuration: const Duration(milliseconds: 80),
        );

    test('adds a renderer from a description url without changing status',
        () async {
      discovery = discoveryWith((_) async => rendererXml());
      final service = build();
      expect(service.status, CastStatus.idle);

      final device = await service.addManualRenderer(Uri.parse(lanLocation));

      expect(device, isNotNull);
      expect(device!.udn, 'uuid:manual-tv');
      expect(device.friendlyName, '客厅电视');
      expect(device.isLoopback, isFalse);
      expect(service.devices.map((d) => d.udn), contains('uuid:manual-tv'));
      // Resolution is dialog-local and must never mutate connection state.
      expect(service.status, CastStatus.idle);
      expect(service.errorMessage, isNull);
    });

    test('returns null and stays idle when the description is unreachable',
        () async {
      discovery =
          discoveryWith((_) async => throw StateError('connection refused'));
      final service = build();

      final device = await service.addManualRenderer(Uri.parse(lanLocation));

      expect(device, isNull);
      expect(service.status, CastStatus.idle);
      expect(service.errorMessage, isNull);
      expect(service.devices, isEmpty);
    });

    test('returns null and stays idle for a non-MediaRenderer document',
        () async {
      discovery = discoveryWith(
        (_) async =>
            '<root><device><deviceType>urn:schemas-upnp-org:device:'
            'MediaServer:1</deviceType><UDN>uuid:nas</UDN></device></root>',
      );
      final service = build();

      final device = await service.addManualRenderer(Uri.parse(lanLocation));

      expect(device, isNull);
      expect(service.status, CastStatus.idle);
      expect(service.devices, isEmpty);
    });
  });

  group('cast context persistence', () {
    test('saves the current drama/episode/index after a successful connect',
        () async {
      final contextStore = _FakeContextStore();
      final service = build(contextStore: contextStore);

      final connected = await connect(service, index: 1);

      expect(connected, isTrue);
      expect(contextStore.saved, hasLength(1));
      final saved = contextStore.saved.single;
      expect(saved.drama.id, detail.drama.id);
      expect(saved.episode.id, detail.episodes[1].id);
      expect(saved.episodeIndex, 1);
      expect(saved.episodeTitle, '第2集');
    });

    test('saves the new episode after a successful next() switch', () async {
      final contextStore = _FakeContextStore();
      final service = build(contextStore: contextStore);
      await connect(service);

      await service.next();

      expect(contextStore.saved, hasLength(2));
      final switched = contextStore.saved.last;
      expect(switched.episodeIndex, 1);
      expect(switched.episode.number, 2);
      expect(switched.episodeTitle, '第2集');
    });

    test('makes no save calls when no context store is injected', () async {
      final unusedStore = _FakeContextStore();
      final service = build();

      await connect(service);
      await service.next();

      expect(unusedStore.saved, isEmpty);
      expect(unusedStore.clears, 0);
    });

    test('does not save when the connect path fails before playing',
        () async {
      final contextStore = _FakeContextStore();
      final service = build(contextStore: contextStore);

      final connected = await connect(service, withPlan: plan(url: ''));

      expect(connected, isFalse);
      expect(service.status, CastStatus.error);
      expect(contextStore.saved, isEmpty);
    });

    test('does not save when the next-episode plan is unsupported',
        () async {
      final contextStore = _FakeContextStore();
      final service = build(contextStore: contextStore);
      await connect(service);
      contextStore.saved.clear();
      repository.resolveFallback = true;

      final advanced = await service.next();

      expect(advanced, isFalse);
      expect(contextStore.saved, isEmpty);
    });
  });
}
