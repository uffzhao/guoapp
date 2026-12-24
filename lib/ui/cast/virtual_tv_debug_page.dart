import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../cast/cast_error_mapper.dart';
import '../../cast/cast_playback_context.dart';
import '../../cast/cast_protocol.dart';
import '../../cast/cast_lan_exit.dart';
import '../../cast/virtual_receiver_host.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import '../widgets/group_card.dart';

/// Loopback ports exposed by the Swift receiver (see AGENTS.md / spec).
const String castReceiverSsdpEndpoint = '127.0.0.1:19001';
const String castReceiverHttpEndpoint = '127.0.0.1:18080';

/// Builds the embedded native TV surface. A seam at the platform-view
/// boundary so widget tests can substitute a plain marker (a real
/// [UiKitView] requires the iOS factory registered by the runner).
typedef VirtualTvViewBuilder = Widget Function(BuildContext context);

Widget _defaultPlatformView(BuildContext context) =>
    const VirtualTvPlatformView();

/// Production embedded view hosting the iOS virtual TV AVPlayerLayer and its
/// native status overlays. Only created while the receiver is running.
class VirtualTvPlatformView extends StatelessWidget {
  const VirtualTvPlatformView({super.key});

  @override
  Widget build(BuildContext context) =>
      const UiKitView(viewType: castReceiverViewType);
}

/// 设置 → 诊断：本机虚拟电视调试页。
///
/// 开关即接收器保活意图：开启后离开本页接收器仍在后台（无界面）运行，供播放页
/// TV 入口发现并投屏；关闭则立即停止 SSDP/HTTP 并释放端口。页面本身只承载
/// [UiKitView] 画面镜像，离开即随页面释放。
class VirtualTvDebugPage extends StatefulWidget {
  const VirtualTvDebugPage({
    super.key,
    required this.store,
    this.host,
    this.viewBuilder,
  });

  final LocalStore store;

  /// Optional channel host / platform-view builder overrides (test seams).
  final VirtualReceiverHost? host;
  final VirtualTvViewBuilder? viewBuilder;

  @override
  State<VirtualTvDebugPage> createState() => _VirtualTvDebugPageState();
}

class _VirtualTvDebugPageState extends State<VirtualTvDebugPage> {
  static const _viewKey = ValueKey<String>('virtual-tv-platform-view');

  late final VirtualReceiverHost _host = widget.host ?? VirtualReceiverHost();
  late final VirtualTvViewBuilder _buildView =
      widget.viewBuilder ?? _defaultPlatformView;

  StreamSubscription<VirtualReceiverStatus>? _sub;
  VirtualReceiverStatus _status = const VirtualReceiverStatus(
    running: false,
    state: castStateNoMedia,
    position: 0,
    duration: 0,
    volume: 0,
    muted: false,
  );
  bool _running = false;
  bool _busy = false;
  String? _error;

  // Playback health self-check state (Task 17).
  CastPlaybackHealth? _health;
  bool _healthBusy = false;
  String? _healthError;

  // LAN media exit self-check state (Go token-gated 0.0.0.0 listener).
  AppRepository? _repository;
  bool _lanBusy = false;
  CastLanEndpoint? _lanEndpoint;
  String? _lanError;

  // Standalone URL playback card (Task 23): verifies the picture after the
  // player route — and its cast-owned Go sessions — have been torn down.
  late final TextEditingController _urlController = TextEditingController(
    text: _status.mediaUrl ?? '',
  );
  final FocusNode _urlFocus = FocusNode();
  bool _urlEdited = false;
  bool _urlBusy = false;
  String? _urlError;
  String? _urlInfo;

  /// Session id of the replay plan currently held by this page. Revoked
  /// before every subsequent replay and synchronously on dispose.
  String? _replaySession;
  late final CastContextStore _contextStore = LocalStoreCastContextStore(
    widget.store,
  );

  // In-page transport card (Task 27).
  bool _transportBusy = false;
  String? _transportError;
  double? _seekDrag;
  double? _volumeDrag;

  // Built-in media analysis card (Task 27).
  bool _probeBusy = false;
  String? _probeError;
  CastMediaProbeInfo? _probeInfo;

  @override
  void initState() {
    super.initState();
    _sub = _host.status.listen(_onStatus, onError: _onStatusError);
    _reconcile();
  }

  @override
  void dispose() {
    _sub?.cancel();
    // A self-check start is owned by this page: never leave the 0.0.0.0
    // listener behind after leaving diagnostics. An exit owned by an active
    // cast session is not reflected here (no status query FFI), so this only
    // revokes what this page started.
    if (_lanEndpoint != null) {
      final repository = _repository;
      // Invoke immediately (not deferred to the event queue) so teardown is
      // guaranteed to start even when dispose runs during widget replacement.
      unawaited(
        Future.sync(() => repository?.castLanStop()).catchError((_) {}),
      );
    }
    // Revoke the replay session held by the URL-playback card. The release
    // is kicked off synchronously so it starts even if the widget tree is
    // being replaced.
    final replaySession = _replaySession;
    if (replaySession != null) {
      final repository = _repository;
      _replaySession = null;
      unawaited(
        Future.sync(
          () => repository?.release(replaySession),
        ).catchError((_) {}),
      );
    }
    _urlController.dispose();
    _urlFocus.dispose();
    // 保活按开关状态决定：开启时离开页面接收器继续运行（供投屏），关闭时
    // 接收器已在 _setEnabled(false) 中停止，这里不重复 stop。
    super.dispose();
  }

  void _onStatus(VirtualReceiverStatus status) {
    if (!mounted) return;
    setState(() {
      _status = status;
      _running = status.running;
      _error = null;
      // Keep the field in sync with the receiver's latest media URL while the
      // user has not focused or manually edited it; a null URL (stopped)
      // preserves the last value for an easy re-play.
      final mediaUrl = status.mediaUrl;
      if (mediaUrl != null &&
          !_urlFocus.hasFocus &&
          !_urlEdited &&
          mediaUrl != _urlController.text) {
        _urlController.text = mediaUrl;
      }
    });
  }

  void _onStatusError(Object error) {
    if (!mounted) return;
    final message = error is PlatformException
        ? (error.message ?? error.code)
        : '$error';
    setState(() => _error = message);
  }

  /// 按持久化开关与原生实际状态对齐：开关开但接收器未运行（如冷启动后）则拉起；
  /// 原生 start 本身幂等，不会产生重复监听。
  Future<void> _reconcile() async {
    if (!widget.store.castVirtualReceiver) return;
    final already = await _host.isRunning();
    if (!mounted || already) return;
    await _setEnabled(true);
  }

  Future<void> _onSwitch(bool value) async {
    if (_busy) return;
    await _setEnabled(value);
  }

  Future<void> _setEnabled(bool enabled) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (enabled) {
        final ok = await _host.start();
        if (!ok) {
          throw PlatformException(code: 'CAST_START_FAILED', message: '接收器未就绪');
        }
        await widget.store.setCastVirtualReceiver(true);
        if (mounted) setState(() => _running = true);
      } else {
        await _host.stop();
        await widget.store.setCastVirtualReceiver(false);
        if (mounted) {
          setState(() {
            _running = false;
            _status = VirtualReceiverStatus(
              running: false,
              state: castStateNoMedia,
              position: 0,
              duration: 0,
              volume: _status.volume,
              muted: _status.muted,
            );
          });
        }
      }
    } on PlatformException catch (error) {
      await _fail(
        enabled,
        '虚拟电视${enabled ? '启动' : '停止'}失败：${error.message ?? error.code}',
      );
    } catch (error) {
      await _fail(enabled, '虚拟电视${enabled ? '启动' : '停止'}失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _fail(bool enabling, String message) async {
    if (enabling) await widget.store.setCastVirtualReceiver(false);
    if (!mounted) return;
    setState(() {
      _error = message;
      if (enabling) _running = false;
    });
  }

  String _stateLabel(String state) => switch (state) {
    castStatePlaying => '播放中',
    castStatePaused => '已暂停',
    castStateStopped => '已停止',
    castStateTransitioning => '加载中',
    _ => '待机',
  };

  /// Pulls a one-shot AV engine + render-layer health snapshot from native.
  Future<void> _refreshHealth() async {
    if (_healthBusy) return;
    await _fetchHealth();
  }

  Future<void> _fetchHealth() async {
    setState(() {
      _healthBusy = true;
      _healthError = null;
    });
    try {
      final health = await _host.playbackHealth();
      if (mounted) setState(() => _health = health);
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _healthError = error.message ?? error.code);
      }
    } catch (error) {
      if (mounted) setState(() => _healthError = '$error');
    } finally {
      if (mounted) setState(() => _healthBusy = false);
    }
  }

  /// Re-binds every attached view to the current engine's AVPlayer, then
  /// refreshes the health snapshot so the card reflects the recovery.
  Future<void> _onRebindViews() async {
    if (_healthBusy || !_running) return;
    try {
      await _host.rebindViews();
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _healthError = error.message ?? error.code);
      }
      return;
    } catch (error) {
      if (mounted) setState(() => _healthError = '$error');
      return;
    }
    await _fetchHealth();
  }

  Future<void> _startLanExit() async {
    final repository = _repository;
    if (repository == null || _lanBusy || _lanEndpoint != null) return;
    setState(() {
      _lanBusy = true;
      _lanError = null;
    });
    try {
      final endpoint = await repository.castLanStart();
      if (mounted) setState(() => _lanEndpoint = endpoint);
    } catch (error) {
      if (mounted) {
        setState(
          () => _lanError = error is AppFailure ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _lanBusy = false);
    }
  }

  Future<void> _stopLanExit() async {
    final repository = _repository;
    if (repository == null || _lanBusy || _lanEndpoint == null) return;
    setState(() => _lanBusy = true);
    try {
      await repository.castLanStop();
      if (mounted) {
        setState(() {
          _lanEndpoint = null;
          _lanError = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _lanError = error is AppFailure ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _lanBusy = false);
    }
  }

  // --- Standalone URL playback (Task 23) -----------------------------------

  void _onUrlChanged(String value) {
    setState(() {
      _urlEdited = true;
      _urlError = null;
      _urlInfo = null;
    });
  }

  /// Plays an arbitrary http(s) URL directly on the running receiver, with no
  /// dependency on a live cast session. Both Dart and native sides validate
  /// the scheme; failures stay inside the card as Chinese text.
  Future<void> _playUrl() async {
    if (_urlBusy || !_running) return;
    final url = _urlController.text.trim();
    final uri = Uri.tryParse(url);
    if (url.isEmpty ||
        uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      setState(() {
        _urlError = '请输入合法的 http(s) 播放地址';
        _urlInfo = null;
      });
      return;
    }
    setState(() {
      _urlBusy = true;
      _urlError = null;
      _urlInfo = null;
    });
    try {
      await _host.playUrl(url);
      if (!mounted) return;
      setState(() {
        _urlBusy = false;
        _urlInfo = '已下发播放地址，虚拟电视开始播放';
        _urlEdited = false;
      });
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _urlBusy = false;
        _urlError = error.message ?? error.code;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _urlBusy = false;
        _urlError = '播放失败：$error';
      });
    }
  }

  /// Re-resolves a fresh plaintext plan for the last cast episode and plays
  /// it on the receiver. The previous replay session (if any) is revoked
  /// first; unsupported or failed plans are released immediately so the Go
  /// session pool never leaks.
  Future<void> _replayEpisode() async {
    if (_urlBusy || !_running) return;
    final context = _contextStore.load();
    final repository = _repository;
    if (context == null || repository == null) return;
    setState(() {
      _urlBusy = true;
      _urlError = null;
      _urlInfo = null;
    });
    final plan = await _resolveReplayPlan(repository, context);
    if (plan == null) return;
    await _releaseQuietly(repository, _replaySession);
    try {
      await _host.playUrl(plan.url);
    } on Object catch (error) {
      await _releaseQuietly(repository, plan.session);
      if (!mounted) return;
      setState(() {
        _urlBusy = false;
        _urlError = error is PlatformException
            ? (error.message ?? error.code)
            : '播放失败：$error';
      });
      return;
    }
    if (!mounted) {
      await _releaseQuietly(repository, plan.session);
      return;
    }
    setState(() {
      _urlBusy = false;
      _replaySession = plan.session;
      _urlInfo = '已重新解析并播放：${context.episodeTitle}';
      _urlEdited = false;
      _urlController.text = plan.url;
    });
  }

  /// Resolves and validates the replay plan, surfacing Chinese errors inside
  /// the card. Returns null when the caller must stop (failure, unsupported
  /// plan or unmounted page); the plan session is released on every failure.
  Future<PlaybackPlan?> _resolveReplayPlan(
    AppRepository repository,
    CastPlaybackContext context,
  ) async {
    final PlaybackPlan resolved;
    try {
      resolved = await repository.resolve(context.drama, context.episode);
    } on Object catch (error) {
      if (!mounted) return null;
      setState(() {
        _urlBusy = false;
        _urlError = castResolveErrorMessage(error, fallback: '无法获取投屏播放地址');
      });
      return null;
    }
    if (resolved.url.isEmpty || resolved.decryptionKey.isNotEmpty) {
      await _releaseQuietly(repository, resolved.session);
      if (!mounted) return null;
      setState(() {
        _urlBusy = false;
        _urlError = '当前集暂不支持投屏，请稍后重试或换一集';
      });
      return null;
    }
    return resolved;
  }

  Future<void> _releaseQuietly(
    AppRepository repository,
    String? session,
  ) async {
    if (session == null || session.isEmpty) return;
    try {
      await repository.release(session);
    } on Object {
      // Best-effort revocation: a release failure must not block playback.
    }
  }

  // --- In-page transport (Task 27) -----------------------------------------

  /// Runs one transport command with shared busy/error handling. Native
  /// error text already is Chinese; generic errors are wrapped in Chinese.
  Future<void> _runTransport(Future<void> Function() command) async {
    if (_transportBusy) return;
    setState(() {
      _transportBusy = true;
      _transportError = null;
    });
    try {
      await command();
      if (!mounted) return;
      setState(() => _transportBusy = false);
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _transportBusy = false;
        _transportError = error.message ?? error.code;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _transportBusy = false;
        _transportError = '播控失败：$error';
      });
    }
  }

  void _commitSeek(double seconds) {
    setState(() => _seekDrag = null);
    unawaited(_runTransport(() => _host.seekPlayback(seconds)));
  }

  void _commitVolume(double value) {
    setState(() => _volumeDrag = null);
    unawaited(_runTransport(() => _host.setPlaybackVolume(value.round())));
  }

  // --- Copy helpers (Task 27) ----------------------------------------------

  void _showCopiedSnack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _copyMediaUrl() async {
    final url = _status.mediaUrl;
    if (url == null || url.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    _showCopiedSnack('已复制媒体地址');
  }

  // --- Built-in media analysis (Task 27) -----------------------------------

  String? get _currentMediaUrl {
    final url = _status.mediaUrl;
    return (url != null && url.isNotEmpty) ? url : null;
  }

  Future<void> _analyzeMedia() async {
    final url = _currentMediaUrl;
    if (url == null || _probeBusy) return;
    setState(() {
      _probeBusy = true;
      _probeError = null;
    });
    try {
      final info = await _host.analyzeMedia(url);
      if (!mounted) return;
      setState(() {
        _probeBusy = false;
        _probeInfo = info;
      });
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _probeBusy = false;
        _probeError = error.message ?? error.code;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _probeBusy = false;
        _probeError = '媒体分析失败：$error';
      });
    }
  }

  Future<void> _copyProbeReport() async {
    final info = _probeInfo;
    if (info == null) return;
    await Clipboard.setData(ClipboardData(text: _buildProbeReport(info)));
    if (!mounted) return;
    _showCopiedSnack('已复制分析信息');
  }

  /// Whole-number doubles render without a decimal point (25.0 -> "25");
  /// others keep up to two decimals with trailing zeros trimmed
  /// (29.97 -> "29.97", 29.50 -> "29.5").
  String _trimNumber(double value) {
    if (value == value.roundToDouble()) return value.toInt().toString();
    return value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  String _formatBitRate(double bitsPerSecond) {
    if (bitsPerSecond >= 1000000) {
      return '${_trimNumber(bitsPerSecond / 1000000)} Mbps';
    }
    return '${_trimNumber(bitsPerSecond / 1000)} kbps';
  }

  String _buildProbeReport(CastMediaProbeInfo info) {
    final lines = <String>['媒体分析结果'];
    if (info.hasVideo) {
      lines.add('视频编码：${info.videoCodecName}（${info.videoCodec}）');
      if (info.profile.isNotEmpty) {
        lines.add('编码档位：${info.profile} ${info.level}');
      }
      if (info.width > 0) {
        lines.add('分辨率：${info.width} × ${info.height}');
      }
    }
    // Self-gated like the on-card rows: partial payloads keep these lines
    // even when codec metadata is absent.
    if (info.frameRate > 0) {
      lines.add('帧率：${_trimNumber(info.frameRate)} fps');
    }
    if (info.bitRate > 0) lines.add('码率：${_formatBitRate(info.bitRate)}');
    if (info.durationSeconds > 0) {
      lines.add('时长：${formatRelTime(info.durationSeconds)}');
    }
    if (info.hasAudio) {
      lines.add('音频编码：${info.audioCodecName}（${info.audioCodec}）');
      if (info.audioSampleRate > 0) {
        lines.add('采样率：${_trimNumber(info.audioSampleRate)} Hz');
      }
      if (info.audioChannels > 0) lines.add('声道：${info.audioChannels}');
    }
    return lines.join('\n');
  }

  @override
  Widget build(BuildContext context) {
    _repository = AppScope.of(context).repository;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        if (_error != null) ...[
          _errorStrip(context),
          const SizedBox(height: 12),
        ],
        SettingsCard(
          children: [
            SwitchTile(
              title: '启用虚拟电视',
              subtitle:
                  '在本机模拟 DLNA 媒体渲染器（SSDP $castReceiverSsdpEndpoint / '
                  'HTTP $castReceiverHttpEndpoint），仅供投屏端到端自测',
              value: _running,
              onChanged: _busy ? null : _onSwitch,
            ),
          ],
        ),
        const SizedBox(height: 12),
        _surface(context),
        const SizedBox(height: 12),
        _statusCard(context),
        const SizedBox(height: 12),
        _urlPlayCard(context),
        const SizedBox(height: 12),
        _transportCard(context),
        const SizedBox(height: 12),
        _mediaAnalysisCard(context),
        const SizedBox(height: 12),
        _healthCard(context),
        const SizedBox(height: 12),
        _lanExitCard(context),
      ],
    );
  }

  Widget _surface(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: ColoredBox(
          color: Colors.black,
          child: _running
              ? KeyedSubtree(key: _viewKey, child: _buildView(context))
              : _idleSurface(context),
        ),
      ),
    );
  }

  Widget _idleSurface(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        children: [
          Icon(
            Icons.tv_off_rounded,
            size: 44,
            color: Colors.white.withValues(alpha: 0.7),
          ),
          Text(
            '虚拟电视未开启',
            style: theme.textTheme.titleMedium?.copyWith(color: Colors.white),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              '打开开关后，在播放页点 TV 即可发现「红果鉴虚拟电视」',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: Colors.white.withValues(alpha: 0.7),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusCard(BuildContext context) {
    final position = formatRelTime(_status.position);
    final duration = formatRelTime(_status.duration);
    final volume = _status.muted ? '静音' : '${_status.volume}';
    final runningLabel = _busy
        ? '切换中…'
        : _running
        ? '运行中'
        : '已停止';
    return SettingsCard(
      children: [
        SettingsTile(title: '运行状态', value: runningLabel),
        SettingsTile(title: '播放状态', value: _stateLabel(_status.state)),
        SettingsTile(title: '进度', value: '$position / $duration'),
        SettingsTile(title: '音量', value: volume),
        _currentMediaTile(context),
      ],
    );
  }

  /// 当前媒体地址：可长按选择的 SelectableText + 一键复制，便于把地址贴到
  /// 其他工具核对；无媒体时复制按钮禁用。
  Widget _currentMediaTile(BuildContext context) {
    final theme = Theme.of(context);
    final mediaUrl = _status.mediaUrl;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '当前媒体',
                  style: theme.textTheme.bodyLarge,
                ),
              ),
              IconButton(
                tooltip: '复制媒体地址',
                visualDensity: VisualDensity.compact,
                onPressed: mediaUrl == null ? null : _copyMediaUrl,
                icon: const Icon(Icons.copy_rounded, size: 20),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            mediaUrl ?? '暂无投屏内容',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 独立于投屏会话的 URL 播放卡：退出播放页（投屏会话被回收）后，仍可直接
  /// 让接收器播放任意 http(s) 直链，或按最近一次投屏上下文重新解析重播。
  Widget _urlPlayCard(BuildContext context) {
    final theme = Theme.of(context);
    final hasContext = _contextStore.load() != null;
    final playEnabled =
        _running && !_urlBusy && _urlController.text.trim().isNotEmpty;
    final replayEnabled = _running && !_urlBusy && hasContext;
    return SettingsCard(
      children: [
        const SettingsTile(
          title: 'URL 播放',
          subtitle: '不依赖投屏会话，直接让虚拟电视播放指定地址；退出播放页后可用它独立验证画面',
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            controller: _urlController,
            focusNode: _urlFocus,
            onChanged: _onUrlChanged,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              isDense: true,
              hintText: 'http(s):// 视频直链（mp4 等）',
            ),
          ),
        ),
        if (_urlError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              _urlError!,
              style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
            ),
          ),
        if (_urlInfo != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              _urlInfo!,
              style: TextStyle(color: theme.colorScheme.primary, fontSize: 12),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              FilledButton.tonal(
                onPressed: replayEnabled ? _replayEpisode : null,
                child: Text(hasContext ? '重播当前剧集' : '暂无投屏记录'),
              ),
              FilledButton(
                onPressed: playEnabled ? _playUrl : null,
                child: const Text('播放 URL'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 页内播控卡：不离开调试页即可暂停 / 继续 / 停止、拖动进度与音量。
  /// 运行态与媒体是否存在共同门控按钮，避免向空闲接收器下发无效指令。
  Widget _transportCard(BuildContext context) {
    final theme = Theme.of(context);
    final controlsEnabled = _running && _status.hasMedia && !_transportBusy;
    final seekEnabled = controlsEnabled && _status.duration > 0;
    final volumeEnabled = _running && !_transportBusy;

    final seekMax = _status.duration > 0 ? _status.duration : 1.0;
    final seekValue = (_seekDrag ?? _status.position)
        .clamp(0.0, seekMax)
        .toDouble();
    final volumeValue = (_volumeDrag ?? _status.volume.toDouble())
        .clamp(0.0, 100.0)
        .toDouble();

    return SettingsCard(
      children: [
        const SettingsTile(
          title: '播控',
          subtitle: '不离开本页即可暂停、继续、停止，拖动进度与调节接收器音量',
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 20,
            children: [
              IconButton.filledTonal(
                tooltip: '暂停',
                onPressed: controlsEnabled
                    ? () => unawaited(_runTransport(_host.pausePlayback))
                    : null,
                iconSize: 30,
                icon: const Icon(Icons.pause_rounded),
              ),
              IconButton.filled(
                tooltip: '继续播放',
                onPressed: controlsEnabled
                    ? () => unawaited(_runTransport(_host.resumePlayback))
                    : null,
                iconSize: 30,
                icon: const Icon(Icons.play_arrow_rounded),
              ),
              IconButton(
                tooltip: '停止',
                onPressed: controlsEnabled
                    ? () => unawaited(_runTransport(_host.stopPlayback))
                    : null,
                iconSize: 30,
                icon: const Icon(Icons.stop_rounded),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              SizedBox(
                width: 64,
                child: Text(
                  formatRelTime(seekValue),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              Expanded(
                child: Slider(
                  key: const ValueKey<String>('transport-seek-slider'),
                  value: seekValue,
                  max: seekMax,
                  onChanged: seekEnabled
                      ? (value) => setState(() => _seekDrag = value)
                      : null,
                  onChangeEnd: seekEnabled ? _commitSeek : null,
                ),
              ),
              SizedBox(
                width: 64,
                child: Text(
                  formatRelTime(seekMax),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 16, 4),
          child: Row(
            children: [
              Icon(
                volumeValue == 0
                    ? Icons.volume_off_rounded
                    : Icons.volume_down_rounded,
                size: 22,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              Expanded(
                child: Slider(
                  key: const ValueKey<String>('transport-volume-slider'),
                  value: volumeValue,
                  max: 100,
                  onChanged: volumeEnabled
                      ? (value) => setState(() => _volumeDrag = value)
                      : null,
                  onChangeEnd: volumeEnabled ? _commitVolume : null,
                ),
              ),
              SizedBox(
                width: 34,
                child: Text(
                  '${volumeValue.round()}',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_transportError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Text(
              _transportError!,
              style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
            ),
          ),
      ],
    );
  }

  /// 媒体分析卡：对当前媒体地址做原生 AVFoundation 探测，输出编码族 /
  /// Profile·Level / 分辨率 / 帧率 / 码率 / 音频参数，并支持整份报告复制。
  Widget _mediaAnalysisCard(BuildContext context) {
    final theme = Theme.of(context);
    final url = _currentMediaUrl;
    final info = _probeInfo;
    return SettingsCard(
      children: [
        SettingsTile(
          title: '媒体分析',
          subtitle: '读取当前媒体的编码（H.265/H.264）、Profile/Level、分辨率、帧率、码率与音频参数，替代手工 ffprobe',
          trailing: IconButton(
            tooltip: '分析当前媒体',
            visualDensity: VisualDensity.compact,
            onPressed: (url == null || _probeBusy) ? null : _analyzeMedia,
            icon: _probeBusy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.science_rounded, size: 20),
          ),
        ),
        if (url == null)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              '暂无当前媒体，投屏或播放后可分析',
              style: TextStyle(fontSize: 12),
            ),
          ),
        if (_probeError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              _probeError!,
              style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
            ),
          ),
        if (info != null) ...[
          if (info.hasVideo) ...[
            SettingsTile(
              title: '视频编码',
              value: '${info.videoCodecName}（${info.videoCodec}）',
            ),
            if (info.profile.isNotEmpty)
              SettingsTile(
                title: '编码档位',
                value: '${info.profile} ${info.level}',
              ),
            if (info.width > 0)
              SettingsTile(
                title: '分辨率',
                value: '${info.width} × ${info.height}',
              ),
          ],
          // Frame rate / bitrate self-gate on their own fields so a partial
          // payload missing codec metadata still renders the available rows.
          if (info.frameRate > 0)
            SettingsTile(
              title: '帧率',
              value: '${_trimNumber(info.frameRate)} fps',
            ),
          if (info.bitRate > 0)
            SettingsTile(title: '码率', value: _formatBitRate(info.bitRate)),
          if (info.durationSeconds > 0)
            SettingsTile(
              title: '时长',
              value: formatRelTime(info.durationSeconds),
            ),
          if (info.hasAudio) ...[
            SettingsTile(
              title: '音频编码',
              value: '${info.audioCodecName}（${info.audioCodec}）',
            ),
            if (info.audioSampleRate > 0)
              SettingsTile(
                title: '采样率',
                value: '${_trimNumber(info.audioSampleRate)} Hz',
              ),
            if (info.audioChannels > 0)
              SettingsTile(title: '声道', value: '${info.audioChannels}'),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 12, 12),
            child: Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonalIcon(
                onPressed: _copyProbeReport,
                icon: const Icon(Icons.copy_rounded, size: 18),
                label: const Text('复制分析信息'),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _healthCard(BuildContext context) {
    final theme = Theme.of(context);
    final health = _health;
    final readyForDisplay = health?.layerReady ?? false;
    final layerSizeOk = health?.hasLayerSize ?? false;
    return SettingsCard(
      children: [
        SettingsTile(
          title: '播放自检',
          subtitle: '引擎状态、画面层就绪与尺寸，用于确认投屏画面实时渲染；有声无画时点「重新绑定画面」',
          trailing: IconButton(
            onPressed: _healthBusy ? null : _refreshHealth,
            icon: const Icon(Icons.refresh_rounded, size: 20),
            tooltip: '刷新自检',
          ),
        ),
        if (_healthError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              _healthError!,
              style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
            ),
          ),
        if (health == null)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text('尚未采集，点右上角刷新', style: TextStyle(fontSize: 12)),
          )
        else ...[
          SettingsTile(title: '接收器', value: health.running ? '运行中' : '未运行'),
          SettingsTile(
            title: '引擎挂载',
            value: health.engineMounted ? '已挂载' : '未挂载',
          ),
          SettingsTile(
            title: '媒体项',
            value: health.hasCurrentItem ? '已加载' : '无',
          ),
          SettingsTile(
            title: '项状态',
            value: _itemStatusLabel(health.itemStatus),
          ),
          SettingsTile(
            title: '播放控制',
            value: _timeControlLabel(health.timeControlStatus),
          ),
          SettingsTile(title: '画面层就绪', value: readyForDisplay ? '已出帧' : '未出帧'),
          SettingsTile(
            title: '画面层尺寸',
            value: layerSizeOk
                ? '${health.layerWidth.toStringAsFixed(0)} × ${health.layerHeight.toStringAsFixed(0)}'
                : '0 × 0',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: (_healthBusy || !_running) ? null : _onRebindViews,
                icon: const Icon(Icons.cached_rounded, size: 18),
                label: const Text('重新绑定画面'),
              ),
            ),
          ),
        ],
      ],
    );
  }

  String _itemStatusLabel(String status) => switch (status) {
    'readyToPlay' => '就绪',
    'failed' => '失败',
    'unknown' => '未知',
    _ => '无',
  };

  String _timeControlLabel(String status) => switch (status) {
    'playing' => '播放中',
    'waiting' => '等待中',
    _ => '已暂停',
  };

  Widget _lanExitCard(BuildContext context) {
    final theme = Theme.of(context);
    final running = _lanEndpoint != null;
    final statusLabel = _lanBusy
        ? '切换中…'
        : running
        ? '运行中'
        : '未运行';
    return SettingsCard(
      children: [
        SettingsTile(
          title: '局域网投屏出口（自检）',
          subtitle: '令牌门禁的 0.0.0.0 媒体反代，默认关闭；投屏真实电视时由投屏流程自动启停，此处仅供同 WiFi 连通性自检',
        ),
        SettingsTile(title: '运行状态', value: statusLabel),
        if (running) SettingsTile(title: '电视回连地址', value: _lanEndpoint!.url),
        if (_lanError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              _lanError!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: (_lanBusy || running) ? null : _startLanExit,
                child: const Text('启动出口'),
              ),
              FilledButton.tonal(
                onPressed: (_lanBusy || !running) ? null : _stopLanExit,
                child: const Text('停止出口'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _errorStrip(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        spacing: 10,
        children: [
          Icon(Icons.error_outline_rounded, color: colors.onErrorContainer),
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}
