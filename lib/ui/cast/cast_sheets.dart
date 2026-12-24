import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../cast/cast_device.dart';
import '../../cast/cast_lan_permission.dart';
import '../../cast/cast_protocol.dart';
import '../../cast/cast_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_session.dart';
import '../player/playback_sheets.dart';
import 'virtual_tv_debug_page.dart';

/// 播放页断开投屏后的本机续播入口：仅当用户在面板开启「断开后本机续播」且
/// 断开快照有效时，把本机播放恢复到电视端最后播放的集与位置。偏好关闭时
/// 保持既有行为（本机停在暂停态）。
Future<void> resumeLocalPlaybackAfterCast({
  required LocalStore store,
  required PlaybackSession session,
  required CastDisconnectOutcome outcome,
}) async {
  if (!store.castResumeOnDisconnect) return;
  await session.resumeAfterCasting(
    episodeIndex: outcome.episodeIndex,
    position: outcome.position,
  );
}

/// 投屏发送端入口在 iOS/Android 移动端展示：Dart DLNA 内核与 Go 局域网媒体
/// 出口均平台中立。iOS 可连本机虚拟电视（loopback 自测），Android 连同一
/// 局域网内的真实 DLNA 电视（无本机虚拟接收器）。用 [defaultTargetPlatform]
/// 而非 `dart:io` 以便测试覆盖平台门控。
bool get castEntrySupported =>
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.android;

/// 本机虚拟电视接收器（UiKitView + Swift）仅 iOS 提供；Android 设置→诊断中
/// 不展示该调试入口。
bool get castVirtualReceiverSupported =>
    defaultTargetPlatform == TargetPlatform.iOS;

/// 发起投屏所需的当前播放上下文。首集 [plan] 借自本机 [PlaybackSession]
/// （其 Go 会话归播放页所有，CastService 不释放）。
class CastMedia {
  const CastMedia({
    required this.plan,
    required this.drama,
    required this.episodes,
    required this.index,
  });

  final PlaybackPlan plan;
  final Drama drama;
  final List<Episode> episodes;
  final int index;
}

/// 播放页头部的投屏入口：未连接常规色，连接中/已连接高亮。
class CastButton extends StatelessWidget {
  const CastButton({
    super.key,
    required this.cast,
    required this.onPressed,
    this.color = Colors.white,
    this.activeColor,
    this.iconSize = 24,
    this.extent = 48,
  });

  final CastService cast;
  final VoidCallback? onPressed;
  final Color color;
  final Color? activeColor;
  final double iconSize;
  final double extent;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: cast,
      builder: (context, _) {
        final active = cast.isConnected ||
            cast.status == CastStatus.connecting;
        final colors = Theme.of(context).colorScheme;
        return IconButton(
          onPressed: onPressed,
          icon: const Icon(Icons.tv_rounded),
          iconSize: iconSize,
          tooltip: active ? '正在投屏' : '投屏到电视',
          color: active ? (activeColor ?? colors.primaryFixedDim) : color,
          style: IconButton.styleFrom(
            fixedSize: Size.square(extent),
            padding: EdgeInsets.zero,
          ),
        );
      },
    );
  }
}

/// 打开投屏设备列表底部弹窗；连接成功返回 `true`，取消/下滑关闭返回 null。
Future<bool?> showCastDeviceSheet(
  BuildContext context, {
  required CastService cast,
  required CastMedia media,
}) {
  final theme = playerTheme(context);
  final height = MediaQuery.sizeOf(context).height * .55;
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: theme.colorScheme.surfaceContainerLow,
    constraints: BoxConstraints.tightFor(height: height),
    builder: (_) => Theme(
      data: theme,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: theme.colorScheme.onSurface),
        child: _CastDeviceSheet(cast: cast, media: media),
      ),
    ),
  ).whenComplete(() => unawaited(cast.stopScan()));
}

class _CastDeviceSheet extends StatefulWidget {
  const _CastDeviceSheet({required this.cast, required this.media});

  final CastService cast;
  final CastMedia media;

  @override
  State<_CastDeviceSheet> createState() => _CastDeviceSheetState();
}

class _CastDeviceSheetState extends State<_CastDeviceSheet> {
  String? _connectingUdn;

  @override
  void initState() {
    super.initState();
    final cast = widget.cast;
    if (!cast.isConnected && cast.status != CastStatus.connecting) {
      unawaited(cast.startScan());
    }
  }

  Future<void> _connect(CastDevice device) async {
    setState(() => _connectingUdn = device.udn);
    final media = widget.media;
    final ok = await widget.cast.connect(
      device: device,
      plan: media.plan,
      drama: media.drama,
      episodes: media.episodes,
      index: media.index,
    );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() => _connectingUdn = null);
    }
  }

  Future<void> _openManual() async {
    final device = await showDialog<CastDevice>(
      context: context,
      builder: (_) => _ManualAddressDialog(cast: widget.cast),
    );
    if (!mounted || device == null) return;
    await _connect(device);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHeader(
          children: [
            const Expanded(child: Text('投屏到电视', style: sheetTitle)),
            IconButton(
              onPressed: () => unawaited(widget.cast.rescan()),
              icon: const Icon(Icons.refresh_rounded),
              tooltip: '重新扫描',
            ),
            IconButton(
              onPressed: () => Navigator.of(context).pop(),
              icon: const Icon(Icons.close_rounded),
              tooltip: '关闭',
            ),
          ],
        ),
        Expanded(
          child: ListenableBuilder(
            listenable: widget.cast,
            builder: _buildBody,
          ),
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, Widget? _) {
    final cast = widget.cast;
    final devices = cast.devices;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (cast.status == CastStatus.error)
          _CastErrorStrip(message: cast.errorMessage),
        Expanded(
          child: devices.isNotEmpty
              ? _deviceList(devices)
              : cast.scanning
              ? _scanningView()
              : _emptyView(),
        ),
        _manualFooter(context),
      ],
    );
  }

  /// Persistent fallback entry: connect to a renderer by its device-description
  /// address without SSDP/multicast discovery. Available in every state.
  Widget _manualFooter(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Divider(height: 1, color: colors.outlineVariant.withValues(alpha: .5)),
        TextButton.icon(
          onPressed: () => unawaited(_openManual()),
          icon: const Icon(Icons.keyboard_alt_outlined, size: 19),
          label: const Text('手动输入地址'),
        ),
      ],
    );
  }

  Widget _scanningView() {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 30,
            height: 30,
            child: CircularProgressIndicator(strokeWidth: 2.6),
          ),
          const SizedBox(height: 14),
          const Text('正在搜索附近的投屏设备…', style: TextStyle(fontSize: 15)),
          const SizedBox(height: 6),
          Text(
            '请确认投屏设备已开启',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _emptyView() {
    final colors = Theme.of(context).colorScheme;
    final guidance = widget.cast.guidance;
    final subtitle = switch (guidance) {
      CastDiscoveryGuidance.localNetworkDenied =>
        '本地网络权限未开启，请在系统设置中允许后重试',
      CastDiscoveryGuidance.localNetworkUndetermined =>
        '等待本地网络权限授权，或使用手动输入地址',
      CastDiscoveryGuidance.multicastEntitlementMissing =>
        '未获多播授权，已自动单播搜索同网段设备，也可手动输入地址',
      CastDiscoveryGuidance.none => '请确认设备已开启后重新扫描',
    };
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.tv_off_rounded,
            size: 44,
            color: colors.onSurfaceVariant.withValues(alpha: .7),
          ),
          const SizedBox(height: 12),
          const Text('未发现投屏设备', style: TextStyle(fontSize: 15)),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: () => unawaited(widget.cast.rescan()),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('重新扫描'),
          ),
        ],
      ),
    );
  }

  Widget _deviceList(List<CastDevice> devices) {
    final colors = Theme.of(context).colorScheme;
    final busy = _connectingUdn != null;
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
      itemCount: devices.length,
      separatorBuilder: (_, _) => const SizedBox(height: 2),
      itemBuilder: (context, index) {
        final device = devices[index];
        final connecting = _connectingUdn == device.udn;
        return ListTile(
          onTap: busy || connecting ? null : () => unawaited(_connect(device)),
          leading: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: colors.primaryContainer.withValues(alpha: .5),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.tv_rounded, color: colors.primary, size: 22),
          ),
          title: Text(device.friendlyName),
          subtitle: Text(
            device.modelName.isNotEmpty ? device.modelName : 'DLNA 媒体渲染器',
          ),
          trailing: connecting
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                )
              : Icon(Icons.chevron_right_rounded,
                  color: colors.onSurfaceVariant),
        );
      },
    );
  }
}

/// 手动输入渲染器描述地址的对话框：绕开 SSDP/多播直接解析一台 MediaRenderer，
/// 成功后把设备返回给设备列表走统一连接路径；解析失败停留并给出中文提示。
class _ManualAddressDialog extends StatefulWidget {
  const _ManualAddressDialog({required this.cast});

  final CastService cast;

  @override
  State<_ManualAddressDialog> createState() => _ManualAddressDialogState();
}

class _ManualAddressDialogState extends State<_ManualAddressDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final location = parseManualDescriptionUrl(_controller.text);
    if (location == null) {
      setState(() {
        _error = '地址格式不正确，请输入如 192.168.1.10:端口 的设备地址';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final device = await widget.cast.addManualRenderer(location);
    if (!mounted) return;
    if (device == null) {
      setState(() {
        _busy = false;
        _error = '未找到可用的投屏设备，请确认地址、端口，并保持同一网络';
      });
      return;
    }
    Navigator.of(context).pop(device);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('手动输入投屏设备'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => unawaited(_submit()),
            decoration: const InputDecoration(
              hintText: '如 192.168.1.10:52235/description.xml',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: TextStyle(fontSize: 12, color: colors.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed:
              _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : () => unawaited(_submit()),
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                )
              : const Text('连接'),
        ),
      ],
    );
  }
}

/// 设备列表与控制面板共用的错误提示条；可选提供一个动作按钮（如断开投屏）。
class _CastErrorStrip extends StatelessWidget {
  const _CastErrorStrip({required this.message, this.actionLabel, this.onAction});

  final String? message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.only(left: 12, top: 4, bottom: 4),
      decoration: BoxDecoration(
        color: colors.errorContainer.withValues(alpha: .6),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 18, color: colors.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message ?? '连接失败，请重试',
              style: TextStyle(fontSize: 13, color: colors.onErrorContainer),
            ),
          ),
          if (actionLabel != null)
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                foregroundColor: colors.onErrorContainer,
              ),
              child: Text(actionLabel!),
            ),
        ],
      ),
    );
  }
}

/// 已投屏时打开控制面板：设备信息、播放/暂停、Seek、下一集、音量与断开。
///
/// 下滑关闭仅收起面板（投屏继续）；点断开才结束投屏会话。
Future<void> showCastControlSheet(
  BuildContext context, {
  required CastService cast,
  required LocalStore store,
  void Function(CastDisconnectOutcome outcome)? onDisconnected,
}) {
  final theme = playerTheme(context);
  final height = MediaQuery.sizeOf(context).height * .52;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: theme.colorScheme.surfaceContainerLow,
    constraints: BoxConstraints.tightFor(height: height),
    builder: (_) => Theme(
      data: theme,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: theme.colorScheme.onSurface),
        child: _CastControlSheet(
          cast: cast,
          store: store,
          onDisconnected: onDisconnected,
        ),
      ),
    ),
  );
}

class _CastControlSheet extends StatefulWidget {
  const _CastControlSheet({
    required this.cast,
    required this.store,
    this.onDisconnected,
  });

  final CastService cast;
  final LocalStore store;
  final void Function(CastDisconnectOutcome outcome)? onDisconnected;

  @override
  State<_CastControlSheet> createState() => _CastControlSheetState();
}

class _CastControlSheetState extends State<_CastControlSheet> {
  /// Seek 拖动中的秒值；松手后清空并下发一次 Seek。
  double? _seekSeconds;

  /// 音量拖动中的值；拖动时节流下发，松手立即对齐。
  double? _volumeValue;
  Timer? _volumeTimer;

  bool _disconnecting = false;

  @override
  void dispose() {
    _volumeTimer?.cancel();
    super.dispose();
  }

  Future<void> _disconnect() async {
    if (_disconnecting) return;
    setState(() => _disconnecting = true);
    final outcome = await widget.cast.disconnect();
    // The resume callback belongs to the player page below the sheet, so it
    // must fire even if the sheet was dismissed while Stop was in flight.
    if (outcome != null) widget.onDisconnected?.call(outcome);
    if (mounted) Navigator.of(context).pop();
  }

  /// Pushes the on-device virtual TV debug page so the user can verify the
  /// casted video is playing on the receiver. The cast session is never
  /// touched: the SOAP polling loop and the TV-side playback keep running.
  Future<void> _openVirtualTv() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VirtualTvDebugPage(store: widget.store),
      ),
    );
  }

  void _onVolumeChanged(double value) {
    setState(() => _volumeValue = value);
    _volumeTimer?.cancel();
    _volumeTimer = Timer(const Duration(milliseconds: 120), () {
      _volumeTimer = null;
      unawaited(widget.cast.setVolume(value.round()));
    });
  }

  void _commitVolume(double value) {
    _volumeTimer?.cancel();
    _volumeTimer = null;
    setState(() => _volumeValue = null);
    unawaited(widget.cast.setVolume(value.round()));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.cast,
      builder: _buildBody,
    );
  }

  Widget _buildBody(BuildContext context, Widget? _) {
    final cast = widget.cast;
    final colors = Theme.of(context).colorScheme;
    final connected = cast.isConnected;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      cast.device?.friendlyName ?? '投屏设备',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: colors.primaryContainer.withValues(
                              alpha: .6,
                            ),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.cast_connected_rounded,
                                size: 12,
                                color: colors.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '投屏中',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: colors.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (cast.episodeTitle.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              cast.episodeTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: _disconnecting
                    ? null
                    : () => unawaited(_disconnect()),
                icon: _disconnecting
                    ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      )
                    : const Icon(Icons.link_off_rounded),
                tooltip: '断开投屏',
              ),
            ],
          ),
        ),
        if (cast.status == CastStatus.error)
          _CastErrorStrip(
            message: cast.errorMessage,
            actionLabel: '断开投屏',
            onAction: _disconnecting ? null : () => unawaited(_disconnect()),
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _seekRow(connected),
                const SizedBox(height: 4),
                _transportRow(colors, connected),
                const SizedBox(height: 4),
                _volumeRow(colors, connected),
                const SizedBox(height: 4),
                _resumeTile(colors),
                if (castVirtualReceiverSupported) ...[
                  const SizedBox(height: 4),
                  _virtualTvTile(colors),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _seekRow(bool connected) {
    final cast = widget.cast;
    final duration = cast.duration;
    final seekable =
        connected && duration != null && duration.inSeconds > 0;
    final max = seekable ? duration.inSeconds.toDouble() : 1.0;
    final seconds = (_seekSeconds ?? cast.position.inSeconds.toDouble())
        .clamp(0.0, max)
        .toDouble();
    return Row(
      children: [
        SizedBox(
          width: 56,
          child: Text(
            seekable ? formatRelTime(seconds) : '--:--',
            style: const TextStyle(
              fontSize: 12,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: _seekSeconds != null ? 6 : 3,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              thumbShape: RoundSliderThumbShape(
                enabledThumbRadius: _seekSeconds != null ? 8 : 6,
              ),
              overlayShape: SliderComponentShape.noOverlay,
            ),
            child: Slider(
              value: seconds,
              max: max,
              onChanged: seekable
                  ? (value) => setState(() => _seekSeconds = value)
                  : null,
              semanticFormatterCallback: (value) =>
                  formatRelTime(value),
              onChangeEnd: seekable
                  ? (value) {
                      setState(() => _seekSeconds = null);
                      unawaited(
                        cast.seek(Duration(seconds: value.round())),
                      );
                    }
                  : null,
            ),
          ),
        ),
        SizedBox(
          width: 56,
          child: Text(
            seekable ? formatRelTime(max) : '--:--',
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  Widget _transportRow(ColorScheme colors, bool connected) {
    final cast = widget.cast;
    final playing = cast.isPlaying;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton.filled(
          onPressed: !connected
              ? null
              : () => unawaited(playing ? cast.pause() : cast.play()),
          iconSize: 38,
          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
          tooltip: playing ? '暂停' : '播放',
          style: IconButton.styleFrom(
            fixedSize: const Size.square(64),
          ),
        ),
        const SizedBox(width: 28),
        IconButton(
          onPressed: connected && cast.hasNext ? () => unawaited(cast.next())
              : null,
          iconSize: 34,
          color: colors.onSurface,
          icon: const Icon(Icons.skip_next_rounded),
          tooltip: '下一集',
          style: IconButton.styleFrom(
            fixedSize: const Size.square(56),
          ),
        ),
      ],
    );
  }

  Widget _volumeRow(ColorScheme colors, bool connected) {
    final cast = widget.cast;
    final value = (_volumeValue ?? cast.volume.toDouble())
        .clamp(0.0, 100.0)
        .toDouble();
    final muted = value == 0;
    return Row(
      children: [
        Icon(
          muted ? Icons.volume_off_rounded : Icons.volume_down_rounded,
          size: 22,
          color: colors.onSurfaceVariant,
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: SliderComponentShape.noOverlay,
            ),
            child: Slider(
              value: value,
              max: 100,
              onChanged: connected ? _onVolumeChanged : null,
              onChangeEnd: connected ? _commitVolume : null,
            ),
          ),
        ),
        Icon(
          Icons.volume_up_rounded,
          size: 22,
          color: colors.onSurfaceVariant,
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 34,
          child: Text(
            '${value.round()}',
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              color: colors.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  /// Opt-in 开关：断开投屏时从电视当前进度在本机继续播放（默认关闭）。
  Widget _resumeTile(ColorScheme colors) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) => SwitchListTile.adaptive(
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        dense: true,
        value: widget.store.castResumeOnDisconnect,
        onChanged: (value) =>
            unawaited(widget.store.setCastResumeOnDisconnect(value)),
        title: const Text('断开后本机续播', style: TextStyle(fontSize: 14)),
        subtitle: Text(
          '断开投屏时从电视当前进度在本机继续播放',
          style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
        ),
      ),
    );
  }

  /// 直达「投屏虚拟电视」调试页：投屏会话不中断，仅跳转页面供用户验证
  /// 接收器画面与播放状态（iOS-only，Android 无本机虚拟接收器）。
  Widget _virtualTvTile(ColorScheme colors) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      dense: true,
      leading: Icon(Icons.tv_rounded, color: colors.primary, size: 22),
      title: const Text('查看虚拟电视', style: TextStyle(fontSize: 14)),
      subtitle: Text(
        '在本机虚拟电视页面验证投屏画面与播放状态',
        style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
      ),
      trailing: Icon(
        Icons.chevron_right_rounded,
        color: colors.onSurfaceVariant,
      ),
      onTap: () => unawaited(_openVirtualTv()),
    );
  }
}
