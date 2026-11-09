import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../cast/cast_protocol.dart';
import '../../cast/virtual_receiver_host.dart';
import '../../local_store.dart';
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

  late final VirtualReceiverHost _host =
      widget.host ?? VirtualReceiverHost();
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

  @override
  void initState() {
    super.initState();
    _sub = _host.status.listen(_onStatus, onError: _onStatusError);
    _reconcile();
  }

  @override
  void dispose() {
    _sub?.cancel();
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
          throw PlatformException(
            code: 'CAST_START_FAILED',
            message: '接收器未就绪',
          );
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

  @override
  Widget build(BuildContext context) {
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
        SettingsTile(
          title: '当前媒体',
          subtitle: _status.mediaUrl ?? '暂无投屏内容',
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
