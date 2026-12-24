import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core_bridge.dart';
import '../models.dart';
import 'cast_device.dart';
import 'cast_discovery.dart';
import 'cast_dlna_client.dart';
import 'cast_error_mapper.dart';
import 'cast_lan_exit.dart';
import 'cast_lan_permission.dart';
import 'cast_playback_context.dart';

/// High-level cast connection state consumed by the player UI.
enum CastStatus { idle, scanning, connecting, connected, error }

/// Snapshot of the renderer state captured when a cast session ends.
///
/// The player page uses it to resume local playback from the TV's last known
/// episode/position when the user enabled the opt-in resume preference.
/// Pending-connect and idle teardowns produce no snapshot (null).
class CastDisconnectOutcome {
  const CastDisconnectOutcome({
    required this.episodeIndex,
    required this.position,
    this.duration,
  });

  /// Last episode index playing on the renderer (valid in [detail] order).
  final int episodeIndex;

  /// Last renderer position reported by GetPositionInfo polling.
  final Duration position;

  /// Last reported media duration, when known.
  final Duration? duration;
}

/// Builds the SOAP control client for a renderer. Overridden in tests.
typedef CastDlnaClientFactory = DlnaClient Function(CastDevice device);

/// Orchestrates DLNA casting: discovery, connect, 1s status polling, media
/// resolution for episode switches, transport controls and teardown.
///
/// The first episode normally reuses the local [PlaybackSession]'s
/// [PlaybackPlan] (borrowed: this service never releases that session).
/// A borrowed session whose Go proxy fell back to encrypted passthrough
/// (non-empty [PlaybackPlan.decryptionKey], meant for libmpv only) cannot be
/// decoded by the TV's AVPlayer, so a fresh cast-owned plan is re-resolved
/// instead. Plans resolved by [next] for subsequent episodes are cast-owned
/// and released on episode switch, disconnect and dispose, so the Go session
/// pool (max 8) never leaks.
class CastService extends ChangeNotifier {
  CastService({
    required this._repository,
    CastDiscovery? discovery,
    CastDlnaClientFactory? clientFactory,
    CastLanPermission? permission,
    CastContextStore? contextStore,
    this.pollInterval = const Duration(seconds: 1),
    this.maxPollFailures = 3,
  }) : _discovery = discovery ?? CastDiscovery(permission: permission),
       _ownsDiscovery = discovery == null,
       _clientFactory = clientFactory ?? _defaultClientFactory {
    _contextStore = contextStore;
    _discovery.addListener(_onDiscoveryChanged);
  }

  static DlnaClient _defaultClientFactory(CastDevice device) =>
      DlnaClient(device);

  final AppRepository _repository;
  final CastDiscovery _discovery;
  final bool _ownsDiscovery;
  final CastDlnaClientFactory _clientFactory;

  /// Optional persistence for the last successful cast context, enabling the
  /// virtual TV debug page to replay a fresh plan after this page is gone.
  /// Null keeps the historical zero-persistence behaviour.
  late final CastContextStore? _contextStore;
  final Duration pollInterval;
  final int maxPollFailures;

  CastStatus _status = CastStatus.idle;
  String? _errorMessage;
  CastDevice? _device;
  DlnaClient? _client;

  Drama? _drama;
  List<Episode>? _episodes;
  int _index = -1;
  PlaybackPlan? _plan;
  final Set<String> _ownedSessions = <String>{};

  Duration _position = Duration.zero;
  Duration? _duration;
  DlnaTransportState? _transport;
  int _volume = 0;

  // LAN media exit state (only used when the renderer is not loopback).
  bool _lanMode = false;
  CastLanEndpoint? _lanEndpoint;
  String? _lanToken;

  Timer? _pollTimer;
  int _generation = 0;
  int _pollFailures = 0;
  bool _disposed = false;
  Future<void> _commands = Future<void>.value();

  // --- State getters --------------------------------------------------------

  CastStatus get status => _status;
  String? get errorMessage => _errorMessage;
  CastDevice? get device => _device;
  bool get isConnected => _status == CastStatus.connected;
  bool get isPlaying => _transport == DlnaTransportState.playing;

  Duration get position => _position;
  Duration? get duration => _duration;
  DlnaTransportState? get transportState => _transport;
  int get volume => _volume;

  int get episodeIndex => _index;
  String get episodeTitle =>
      (_index >= 0 && _episodes != null && _index < _episodes!.length)
      ? _episodes![_index].title
      : '';
  String? get currentUrl => _plan?.url;

  /// Whether the active cast reaches a physical LAN TV through the token-gated
  /// media exit (false for the on-phone loopback virtual TV).
  bool get lanMode => _lanMode;

  /// Bound address/port of the running LAN exit during a LAN cast.
  CastLanEndpoint? get lanEndpoint => _lanEndpoint;

  bool get hasNext =>
      _episodes != null && _index >= 0 && _index + 1 < _episodes!.length;

  // --- Discovery ------------------------------------------------------------

  List<CastDevice> get devices => _discovery.devices;
  bool get scanning => _discovery.scanning;

  /// Permission-specific explanation for the empty device list, derived from
  /// the latest native capability snapshot observed during a scan.
  CastDiscoveryGuidance get guidance => _discovery.guidance;

  Future<void> startScan() => _discovery.start();
  Future<void> stopScan() => _discovery.stop();
  Future<void> rescan() => _discovery.rescan();

  /// Resolves a renderer from a manually-entered description [location]
  /// (normalise free-form text with `parseManualDescriptionUrl`) without any
  /// SSDP / multicast traffic.
  ///
  /// This is a dialog-local action: it returns the added device (also listed
  /// in [devices]) or `null` when the address is unreachable or does not serve
  /// a MediaRenderer, and never mutates the connection state. The caller then
  /// connects through the single [connect] path, so LAN-exit / loopback
  /// handling is identical to a discovered device.
  Future<CastDevice?> addManualRenderer(Uri location) async {
    try {
      return await _discovery.resolveManualRenderer(location);
    } on Object {
      return null;
    }
  }

  void _onDiscoveryChanged() {
    if (_discovery.scanning) {
      if (_status == CastStatus.idle || _status == CastStatus.error) {
        _status = CastStatus.scanning;
        _errorMessage = null;
      }
    } else if (_status == CastStatus.scanning) {
      _status = CastStatus.idle;
    }
    notifyListeners();
  }

  // --- Connect / disconnect -------------------------------------------------

  Future<bool> connect({
    required CastDevice device,
    required PlaybackPlan plan,
    required Drama drama,
    required List<Episode> episodes,
    required int index,
  }) async {
    if ((_status == CastStatus.connected || _status == CastStatus.connecting) &&
        _device == device) {
      return true;
    }

    await _discovery.stop();
    await _shutdownClient(stopRenderer: true);

    final generation = _generation;
    _status = CastStatus.connecting;
    _errorMessage = null;
    notifyListeners();

    if (plan.url.isEmpty) {
      _enterError('当前剧集暂不可投屏');
      return false;
    }

    // A physical LAN TV cannot reach phone-only loopback URLs: open the
    // token-gated media exit before touching the renderer. Idempotent in Go.
    final lan = !device.isLoopback;
    CastLanEndpoint? endpoint;
    if (lan) {
      try {
        endpoint = await _repository.castLanStart();
      } on Object catch (error) {
        if (!_stale(generation)) {
          _enterError(
            castResolveErrorMessage(
              error,
              fallback: '无法启动局域网投屏，请确认手机与电视连接同一网络',
            ),
          );
        }
        return false;
      }
      if (_stale(generation)) return false;
      // Register the running exit immediately so a preempting disconnect
      // revokes the grant and closes the listener even mid-connect.
      _lanMode = true;
      _lanEndpoint = endpoint;
    }

    // The TV (AVPlayer) only decodes plaintext. A non-empty decryptionKey
    // marks a Go session that fell back to encrypted passthrough for the
    // local libmpv player; hand that URL to the TV would fail to decode.
    // Re-resolve a fresh cast-owned session instead (its proxy prepare may
    // succeed), and abort with a clear message if it cannot serve plaintext.
    var castPlan = plan;
    var castOwnedPlan = false;
    if (castPlan.decryptionKey.isNotEmpty) {
      final resolved = await _resolveCastable(
        drama: drama,
        episode: episodes[index],
        generation: generation,
        unsupportedMessage: '当前集暂不支持投屏，请稍后重试或换一集',
      );
      if (resolved == null) {
        if (lan && !_stale(generation)) await _teardownLanExit();
        return false;
      }
      castPlan = resolved;
      castOwnedPlan = true;
    }

    // Loopback renderer consumes the proxy URL directly; a LAN renderer gets
    // a one-token reverse-proxy URL onto the exact plaintext loopback source.
    var mediaUrl = castPlan.url;
    if (lan) {
      final CastLanGrant grant;
      try {
        grant = await _repository.castLanOpen(castPlan.url);
      } on Object catch (error) {
        if (castOwnedPlan) await _repository.release(castPlan.session);
        if (_stale(generation)) return false;
        await _teardownLanExit();
        _enterError(castResolveErrorMessage(error, fallback: '无法获取投屏播放地址'));
        return false;
      }
      if (_stale(generation)) {
        // The grant was minted after a preempting teardown; nobody else knows
        // this token, so revoke it here.
        await _repository.castLanRelease(grant.token);
        if (castOwnedPlan) await _repository.release(castPlan.session);
        return false;
      }
      _lanToken = grant.token;
      mediaUrl = grant.url;
    }

    final client = _clientFactory(device);
    _client = client;
    _device = device;

    try {
      await client.setUri(mediaUrl, title: episodes[index].title);
      if (_stale(generation)) {
        if (castOwnedPlan) await _repository.release(castPlan.session);
        return false;
      }
      await client.play();
      if (_stale(generation)) {
        if (castOwnedPlan) await _repository.release(castPlan.session);
        return false;
      }
    } on Object {
      if (castOwnedPlan) await _repository.release(castPlan.session);
      if (_stale(generation)) return false;
      if (lan) await _teardownLanExit();
      client.close();
      if (identical(_client, client)) {
        _client = null;
        _device = null;
      }
      _enterError('无法连接投屏设备');
      return false;
    }

    _drama = drama;
    _episodes = episodes;
    _index = index;
    _plan = castPlan;
    if (castOwnedPlan) _ownedSessions.add(castPlan.session);
    _lanMode = lan;
    _lanEndpoint = endpoint;
    _position = Duration.zero;
    _duration = null;
    _transport = null;
    _volume = 0;
    _pollFailures = 0;
    _status = CastStatus.connected;
    notifyListeners();

    await _persistContext();
    _startPolling(generation);
    await _poll(generation);
    return true;
  }

  /// Stops the renderer and tears down the cast session.
  ///
  /// Returns a [CastDisconnectOutcome] holding the last known renderer
  /// episode/position so the player page can optionally resume locally;
  /// returns null when there was no established session to resume (idle, or a
  /// connect that never completed).
  Future<CastDisconnectOutcome?> disconnect() async {
    if (_status == CastStatus.idle && _client == null) return null;
    final resumable = _index >= 0;
    final outcome = resumable
        ? CastDisconnectOutcome(
            episodeIndex: _index,
            position: _position,
            duration: _duration,
          )
        : null;
    await _shutdownClient(stopRenderer: true);
    _status = CastStatus.idle;
    _errorMessage = null;
    notifyListeners();
    return outcome;
  }

  /// Persists the current drama/episode/index so the virtual TV debug page
  /// can re-resolve a fresh plaintext plan after the player route (and its
  /// cast-owned Go sessions) have been torn down. No-op without an injected
  /// store; only catalog index data is stored, never URLs/tokens/session ids.
  Future<void> _persistContext() async {
    final store = _contextStore;
    final drama = _drama;
    final episodes = _episodes;
    if (store == null || drama == null || episodes == null || _index < 0) {
      return;
    }
    await store.save(
      CastPlaybackContext(
        drama: drama,
        episode: episodes[_index],
        episodeIndex: _index,
      ),
    );
  }

  /// Resolves a fresh cast-owned [PlaybackPlan] and verifies its Go proxy
  /// serves plaintext MP4 (empty [PlaybackPlan.decryptionKey]). Unsupported
  /// or empty plans are released immediately. Returns null after entering
  /// the appropriate error state (or when superseded by a newer generation);
  /// callers must treat null as "do not touch the renderer".
  Future<PlaybackPlan?> _resolveCastable({
    required Drama drama,
    required Episode episode,
    required int generation,
    required String unsupportedMessage,
  }) async {
    final PlaybackPlan resolved;
    try {
      resolved = await _repository.resolve(drama, episode);
    } on Object catch (error) {
      if (!_stale(generation)) {
        _enterError(castResolveErrorMessage(error, fallback: '无法获取投屏播放地址'));
      }
      return null;
    }
    if (_stale(generation)) {
      await _repository.release(resolved.session);
      return null;
    }
    if (resolved.url.isEmpty || resolved.decryptionKey.isNotEmpty) {
      if (resolved.session.isNotEmpty) {
        await _repository.release(resolved.session);
      }
      if (!_stale(generation)) _enterError(unsupportedMessage);
      return null;
    }
    return resolved;
  }

  /// Stops polling, optionally sends Stop, closes the client and releases all
  /// cast-owned Go sessions. The first (borrowed) local session is untouched.
  Future<void> _shutdownClient({required bool stopRenderer}) async {
    _generation++;
    _pollTimer?.cancel();
    final client = _client;
    if (client != null) {
      if (stopRenderer) {
        try {
          await client.stop();
        } on Object {
          // Renderer may already be offline; teardown must still complete.
        }
      }
      client.close();
    }
    final lanToken = _lanToken;
    final lanActive = _lanMode;
    _lanToken = null;
    _lanEndpoint = null;
    _lanMode = false;
    await _releaseOwnedSessions();
    if (lanToken != null && lanToken.isNotEmpty) {
      await _repository.castLanRelease(lanToken);
    }
    if (lanActive) await _stopLanExit();
    _client = null;
    _device = null;
    _plan = null;
    _drama = null;
    _episodes = null;
    _index = -1;
    _position = Duration.zero;
    _duration = null;
    _transport = null;
    _volume = 0;
  }

  /// Best-effort stop of the LAN listener (Go also revokes every grant).
  Future<void> _stopLanExit() async {
    try {
      await _repository.castLanStop();
    } on Object {
      // Teardown must complete even if the core call fails.
    }
  }

  /// Revokes the current grant and closes the LAN exit after a failed
  /// connect of a LAN renderer (or when abandoning a connect before the
  /// renderer has accepted the media).
  Future<void> _teardownLanExit() async {
    final token = _lanToken;
    _lanToken = null;
    _lanEndpoint = null;
    _lanMode = false;
    if (token != null && token.isNotEmpty) {
      await _repository.castLanRelease(token);
    }
    await _stopLanExit();
  }

  Future<void> _releaseOwnedSessions() async {
    if (_ownedSessions.isEmpty) return;
    final sessions = _ownedSessions.toList();
    _ownedSessions.clear();
    for (final session in sessions) {
      await _repository.release(session);
    }
  }

  // --- Transport controls ---------------------------------------------------

  Future<void> play() => _enqueue(() => _control((client) => client.play()));

  Future<void> pause() => _enqueue(() => _control((client) => client.pause()));

  Future<void> toggle() => _enqueue(() async {
    final client = _client;
    if (_status != CastStatus.connected || client == null) return;
    final generation = _generation;
    final DlnaTransportState state;
    try {
      state = await client.getTransportInfo();
      if (_stale(generation)) return;
      if (state == DlnaTransportState.playing) {
        await client.pause();
      } else {
        await client.play();
      }
    } on Object {
      if (!_stale(generation)) _enterError('设备未响应控制指令');
    }
  });

  Future<void> seek(Duration position) => _enqueue(() async {
    final client = _client;
    if (_status != CastStatus.connected || client == null) return;
    final generation = _generation;
    _position = position;
    notifyListeners();
    try {
      await client.seek(position);
    } on Object {
      if (!_stale(generation)) _enterError('设备未响应跳转指令');
    }
  });

  Future<void> setVolume(int value) => _enqueue(() async {
    final client = _client;
    if (_status != CastStatus.connected || client == null) return;
    final generation = _generation;
    final clamped = value.clamp(0, 100);
    _volume = clamped;
    notifyListeners();
    try {
      await client.setVolume(clamped);
    } on Object {
      if (!_stale(generation)) _enterError('设备未响应音量指令');
    }
  });

  Future<void> _control(Future<void> Function(DlnaClient client) action) async {
    final client = _client;
    if (_status != CastStatus.connected || client == null) return;
    final generation = _generation;
    try {
      await action(client);
    } on Object {
      if (!_stale(generation)) _enterError('设备未响应控制指令');
    }
  }

  /// Serialises SOAP commands so rapid UI interactions cannot reorder.
  Future<T> _enqueue<T>(Future<T> Function() action) {
    final next = _commands.catchError((Object _) {}).then((_) => action());
    _commands = next.then((_) {}, onError: (_) {});
    return next;
  }

  // --- Next episode ---------------------------------------------------------

  Future<bool> next() => _enqueue(_next);

  Future<bool> _next() async {
    final client = _client;
    if (_status != CastStatus.connected || client == null || !hasNext) {
      return false;
    }
    final generation = _generation;
    final drama = _drama!;
    final episodes = _episodes!;
    final nextIndex = _index + 1;

    final PlaybackPlan plan;
    try {
      plan = await _repository.resolve(drama, episodes[nextIndex]);
    } on Object catch (error) {
      if (!_stale(generation)) {
        _enterError(castResolveErrorMessage(error, fallback: '无法获取下一集播放地址'));
      }
      return false;
    }
    if (_stale(generation) || !identical(_client, client)) {
      await _repository.release(plan.session);
      return false;
    }
    // The TV cannot decode an encrypted-passthrough session: keep the
    // current episode on the renderer and report the switch as unsupported.
    if (plan.url.isEmpty || plan.decryptionKey.isNotEmpty) {
      await _repository.release(plan.session);
      if (!_stale(generation)) {
        _enterError('下一集暂不支持投屏，请稍后重试或换一集');
      }
      return false;
    }

    // In LAN mode the new episode needs its own grant; the previous token is
    // revoked only after the renderer has accepted the new URL.
    var mediaUrl = plan.url;
    String? newLanToken;
    if (_lanMode) {
      final CastLanGrant grant;
      try {
        grant = await _repository.castLanOpen(plan.url);
      } on Object catch (error) {
        await _repository.release(plan.session);
        if (!_stale(generation)) {
          _enterError(castResolveErrorMessage(error, fallback: '无法获取下一集播放地址'));
        }
        return false;
      }
      if (_stale(generation) || !identical(_client, client)) {
        await _repository.castLanRelease(grant.token);
        await _repository.release(plan.session);
        return false;
      }
      newLanToken = grant.token;
      mediaUrl = grant.url;
    }

    try {
      await client.setUri(mediaUrl, title: episodes[nextIndex].title);
      if (_stale(generation)) {
        if (newLanToken != null) {
          await _repository.castLanRelease(newLanToken);
        }
        await _repository.release(plan.session);
        return false;
      }
      await client.play();
      if (_stale(generation)) {
        if (newLanToken != null) {
          await _repository.castLanRelease(newLanToken);
        }
        await _repository.release(plan.session);
        return false;
      }
    } on Object {
      if (newLanToken != null) await _repository.castLanRelease(newLanToken);
      await _repository.release(plan.session);
      if (!_stale(generation)) _enterError('无法投放下一集');
      return false;
    }

    final previous = _plan;
    final previousToken = _lanToken;
    _plan = plan;
    if (_lanMode) {
      _lanToken = newLanToken;
      if (previousToken != null && previousToken.isNotEmpty) {
        await _repository.castLanRelease(previousToken);
      }
    }
    if (previous != null && _ownedSessions.remove(previous.session)) {
      await _repository.release(previous.session);
    }
    _ownedSessions.add(plan.session);
    _index = nextIndex;
    _position = Duration.zero;
    _duration = null;
    _transport = DlnaTransportState.playing;
    notifyListeners();
    await _persistContext();
    unawaited(_poll(generation));
    return true;
  }

  // --- Polling --------------------------------------------------------------

  void _startPolling(int generation) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      pollInterval,
      (_) => unawaited(_poll(generation)),
    );
  }

  Future<void> _poll(int generation) async {
    final client = _client;
    if (client == null ||
        _status != CastStatus.connected ||
        _stale(generation)) {
      return;
    }
    try {
      final info = await client.getPositionInfo();
      if (_stale(generation) || _status != CastStatus.connected) return;
      final transport = await client.getTransportInfo();
      if (_stale(generation)) return;
      final volume = await client.getVolume();
      if (_stale(generation)) return;
      _position = info.position;
      _duration = info.duration;
      _transport = transport;
      _volume = volume;
      _pollFailures = 0;
      notifyListeners();
    } on Object {
      if (_stale(generation) || _status != CastStatus.connected) return;
      _pollFailures++;
      if (_pollFailures >= maxPollFailures) {
        _enterError('与投屏设备的连接已中断');
      }
    }
  }

  // --- Internals ------------------------------------------------------------

  bool _stale(int generation) => generation != _generation;

  void _enterError(String message) {
    _pollTimer?.cancel();
    _status = CastStatus.error;
    _errorMessage = message;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _pollTimer?.cancel();
    _discovery.removeListener(_onDiscoveryChanged);
    final client = _client;
    final lanToken = _lanToken;
    final lanActive = _lanMode;
    _lanToken = null;
    _lanEndpoint = null;
    _lanMode = false;
    if (client != null) {
      unawaited(
        Future(() async {
          try {
            await client.stop();
          } on Object {
            // Best-effort renderer teardown.
          }
          client.close();
        }),
      );
    }
    unawaited(_releaseOwnedSessions());
    if (lanToken != null && lanToken.isNotEmpty) {
      unawaited(
        Future(() async {
          try {
            await _repository.castLanRelease(lanToken);
          } on Object {
            // Best-effort grant revocation.
          }
        }),
      );
    }
    if (lanActive) unawaited(Future(_stopLanExit));
    if (_ownsDiscovery) _discovery.dispose();
    super.dispose();
  }
}
