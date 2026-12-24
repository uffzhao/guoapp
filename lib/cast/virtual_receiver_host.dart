import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../diary_service.dart';
import '../local_store.dart';

/// Channel names shared with the iOS CastReceiverBridge.
const String castReceiverMethodChannel = 'duanju/cast-receiver';
const String castReceiverEventChannel = 'duanju/cast-receiver/events';

/// Platform view type hosting the virtual TV AVPlayerLayer + overlays.
const String castReceiverViewType = 'duanju/cast-virtual-tv';

/// UPnP transport states mirrored by the receiver (wire values).
const String castStatePlaying = 'PLAYING';
const String castStatePaused = 'PAUSED_PLAYBACK';
const String castStateStopped = 'STOPPED';
const String castStateTransitioning = 'TRANSITIONING';
const String castStateNoMedia = 'NO_MEDIA_PRESENT';

/// A snapshot of the on-device virtual TV receiver, pushed from iOS over the
/// event channel and used to drive the debug page overlays.
class VirtualReceiverStatus {
  const VirtualReceiverStatus({
    required this.running,
    required this.state,
    required this.position,
    required this.duration,
    required this.volume,
    required this.muted,
    this.mediaUrl,
  });

  /// Whether the SSDP/HTTP listeners are up.
  final bool running;

  /// One of the `castState*` constants.
  final String state;
  final double position;
  final double duration;

  /// 0–100.
  final int volume;
  final bool muted;
  final String? mediaUrl;

  bool get isPlaying => state == castStatePlaying;
  bool get hasMedia => mediaUrl != null;

  factory VirtualReceiverStatus.fromJson(Map<String, Object?> json) {
    return VirtualReceiverStatus(
      running: json['running'] as bool? ?? false,
      state: json['state'] as String? ?? castStateNoMedia,
      position: (json['position'] as num?)?.toDouble() ?? 0,
      duration: (json['duration'] as num?)?.toDouble() ?? 0,
      volume: (json['volume'] as num?)?.toInt() ?? 0,
      muted: json['muted'] as bool? ?? false,
      mediaUrl: json['mediaUrl'] as String?,
    );
  }

  @override
  String toString() =>
      'VirtualReceiverStatus(running: $running, state: $state, '
      'position: $position, duration: $duration, volume: $volume, '
      'muted: $muted, mediaUrl: $mediaUrl)';
}

/// Dart-side host for the iOS virtual TV receiver.
///
/// Thin wrapper over the method/event channels; the debug page (Task 8) calls
/// [start]/[stop] and embeds [castReceiverViewType] via a `UiKitView`.
class VirtualReceiverHost {
  VirtualReceiverHost({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel(castReceiverMethodChannel),
       _eventChannel =
           eventChannel ?? const EventChannel(castReceiverEventChannel);

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<VirtualReceiverStatus>? _statusStream;

  /// Starts SSDP/HTTP listeners (idempotent natively).
  Future<bool> start() async {
    final result = await _methodChannel.invokeMethod<bool>('start');
    return result ?? false;
  }

  /// Stops the receiver and releases its player and ports.
  Future<void> stop() => _methodChannel.invokeMethod<void>('stop');

  Future<bool> isRunning() async {
    final result = await _methodChannel.invokeMethod<bool>('isRunning');
    return result ?? false;
  }

  /// Broadcast stream of receiver snapshots; native pushes the current
  /// snapshot immediately on the first listen. The underlying event channel
  /// stream is already broadcast.
  Stream<VirtualReceiverStatus> get status =>
      _statusStream ??= _eventChannel.receiveBroadcastStream().map(
        (event) => VirtualReceiverStatus.fromJson(
          (event as Map).cast<String, Object?>(),
        ),
      );

  /// One-shot diagnostic snapshot of the AV engine + every attached view
  /// layer, for the debug-page "播放自检" card.
  Future<CastPlaybackHealth> playbackHealth() async {
    final result = await _methodChannel.invokeMethod<Map>('playbackHealth');
    return CastPlaybackHealth.fromJson(
      (result ?? const {}).cast<String, Object?>(),
    );
  }

  /// Re-bind every attached view to the current engine's AVPlayer and push a
  /// fresh status snapshot. Recovery action for the "audio plays but the
  /// picture is stale / shows stopped" late-mount symptom.
  Future<void> rebindViews() => _methodChannel.invokeMethod<void>('rebindViews');

  /// Load and play [url] directly on the running receiver, bypassing the
  /// SSDP/SOAP cast session. Lets the debug page verify the picture after the
  /// player page has torn down its cast-owned media session.
  ///
  /// Errors (receiver not running, invalid URL, missing plugin) propagate to
  /// the caller unchanged for UI-level Chinese messaging.
  Future<void> playUrl(String url) =>
      _methodChannel.invokeMethod<void>('playUrl', {'url': url});

  /// Pauses the current item on the running receiver.
  /// Errors propagate unchanged for UI-level Chinese messaging.
  Future<void> pausePlayback() =>
      _methodChannel.invokeMethod<void>('transportPause');

  /// Resumes playback of the current item.
  Future<void> resumePlayback() =>
      _methodChannel.invokeMethod<void>('transportResume');

  /// Stops playback and resets the position natively.
  Future<void> stopPlayback() =>
      _methodChannel.invokeMethod<void>('transportStop');

  /// Seeks to an absolute position in seconds (must be >= 0 natively).
  Future<void> seekPlayback(double seconds) =>
      _methodChannel.invokeMethod<void>('transportSeek', {'seconds': seconds});

  /// Sets the renderer volume; the native valid domain is the UPnP 0..100
  /// range.
  Future<void> setPlaybackVolume(int volume) =>
      _methodChannel
          .invokeMethod<void>('transportSetVolume', {'volume': volume});

  /// Analyzes the media at [url] with AVFoundation and returns its codec /
  /// profile / level / resolution / frame-rate / bitrate parameters,
  /// replacing host-side ffprobe during on-device verification.
  Future<CastMediaProbeInfo> analyzeMedia(String url) async {
    final result = await _methodChannel.invokeMethod<Map>(
      'analyzeMedia',
      {'url': url},
    );
    return CastMediaProbeInfo.fromJson(
      (result ?? const {}).cast<String, Object?>(),
    );
  }
}

/// Starts the on-device virtual TV receiver at app startup when the user has
/// enabled it in settings (LocalStore.castVirtualReceiver).
///
/// Idempotent: checks [VirtualReceiverHost.isRunning] before
/// [VirtualReceiverHost.start], so repeated invocations (hot reload / retry
/// after a bootstrap failure) never issue duplicate `start` calls or duplicate
/// native listeners. The native `start` is itself idempotent, but the
/// `isRunning` guard keeps the Dart side from making redundant channel calls.
///
/// Failures are swallowed and logged via [DiaryService] — a receiver startup
/// problem must never crash the app or block the bootstrap flow.
///
/// No-ops on non-iOS platforms (the Swift receiver + MethodChannel only exist
/// on iOS) and when the user has not enabled the virtual receiver.
Future<void> bootVirtualReceiverIfEnabled({
  required LocalStore store,
  required VirtualReceiverHost host,
  void Function(String message)? log,
}) async {
  if (defaultTargetPlatform != TargetPlatform.iOS) return;
  if (!store.castVirtualReceiver) return;
  final logger = log ?? DiaryService.add;
  try {
    if (await host.isRunning()) return;
    final ok = await host.start();
    logger(
      ok
          ? '[Cast] 虚拟电视接收器冷启动成功'
          : '[Cast] 虚拟电视接收器冷启动失败：原生返回 false',
    );
  } catch (error) {
    logger('[Cast] 虚拟电视接收器冷启动异常：$error');
  }
}

/// AV engine + render-layer health snapshot returned by [playbackHealth].
///
/// Every field has a safe default so a partial / older native payload never
/// crashes the debug card. The seven signals map to the "播放自检" rows.
class CastPlaybackHealth {
  const CastPlaybackHealth({
    required this.running,
    required this.engineMounted,
    required this.hasCurrentItem,
    required this.itemStatus,
    required this.timeControlStatus,
    required this.viewCount,
    required this.readyForDisplayCount,
    required this.layerWidth,
    required this.layerHeight,
    required this.position,
    required this.duration,
  });

  final bool running;
  final bool engineMounted;
  final bool hasCurrentItem;

  /// `unknown` / `readyToPlay` / `failed` / `none`.
  final String itemStatus;

  /// `paused` / `playing` / `waiting`.
  final String timeControlStatus;

  final int viewCount;
  final int readyForDisplayCount;
  final double layerWidth;
  final double layerHeight;
  final double position;
  final double duration;

  bool get layerReady => readyForDisplayCount > 0;
  bool get hasLayerSize => layerWidth > 0 && layerHeight > 0;

  factory CastPlaybackHealth.fromJson(Map<String, Object?> json) {
    return CastPlaybackHealth(
      running: json['running'] as bool? ?? false,
      engineMounted: json['engineMounted'] as bool? ?? false,
      hasCurrentItem: json['hasCurrentItem'] as bool? ?? false,
      itemStatus: json['itemStatus'] as String? ?? 'none',
      timeControlStatus: json['timeControlStatus'] as String? ?? 'paused',
      viewCount: (json['viewCount'] as num?)?.toInt() ?? 0,
      readyForDisplayCount:
          (json['readyForDisplayCount'] as num?)?.toInt() ?? 0,
      layerWidth: (json['layerWidth'] as num?)?.toDouble() ?? 0,
      layerHeight: (json['layerHeight'] as num?)?.toDouble() ?? 0,
      position: (json['position'] as num?)?.toDouble() ?? 0,
      duration: (json['duration'] as num?)?.toDouble() ?? 0,
    );
  }

  @override
  String toString() =>
      'CastPlaybackHealth(running: $running, engineMounted: $engineMounted, '
      'hasCurrentItem: $hasCurrentItem, itemStatus: $itemStatus, '
      'timeControlStatus: $timeControlStatus, viewCount: $viewCount, '
      'readyForDisplayCount: $readyForDisplayCount, layer: ${layerWidth}x$layerHeight, '
      'position: $position, duration: $duration)';
}

/// Codec / profile / level / resolution / bitrate parameters decoded from the
/// native `analyzeMedia` reply for the debug-page media analysis card.
///
/// Every field has a safe default so a partial track layout or an older native
/// payload never crashes the card.
class CastMediaProbeInfo {
  const CastMediaProbeInfo({
    this.videoCodec = '',
    this.videoCodecName = '',
    this.profile = '',
    this.level = '',
    this.width = 0,
    this.height = 0,
    this.frameRate = 0,
    this.bitRate = 0,
    this.durationSeconds = 0,
    this.audioCodec = '',
    this.audioCodecName = '',
    this.audioSampleRate = 0,
    this.audioChannels = 0,
  });

  /// Raw sample-entry fourCC (e.g. `hvc1`, `avc1`); empty without a video track.
  final String videoCodec;

  /// Human-readable codec family (e.g. `H.265/HEVC`).
  final String videoCodecName;
  final String profile;
  final String level;
  final int width;
  final int height;
  final double frameRate;

  /// Estimated video bitrate in bits per second.
  final double bitRate;
  final double durationSeconds;

  /// Raw audio codec fourCC (e.g. `mp4a` / `aac `); empty without audio.
  final String audioCodec;
  final String audioCodecName;
  final double audioSampleRate;
  final int audioChannels;

  bool get hasVideo => videoCodec.isNotEmpty;
  bool get hasAudio => audioCodec.isNotEmpty;

  factory CastMediaProbeInfo.fromJson(Map<String, Object?> json) {
    return CastMediaProbeInfo(
      videoCodec: json['videoCodec'] as String? ?? '',
      videoCodecName: json['videoCodecName'] as String? ?? '',
      profile: json['profile'] as String? ?? '',
      level: json['level'] as String? ?? '',
      width: (json['width'] as num?)?.toInt() ?? 0,
      height: (json['height'] as num?)?.toInt() ?? 0,
      frameRate: (json['frameRate'] as num?)?.toDouble() ?? 0,
      bitRate: (json['bitRate'] as num?)?.toDouble() ?? 0,
      durationSeconds: (json['durationSeconds'] as num?)?.toDouble() ?? 0,
      audioCodec: json['audioCodec'] as String? ?? '',
      audioCodecName: json['audioCodecName'] as String? ?? '',
      audioSampleRate: (json['audioSampleRate'] as num?)?.toDouble() ?? 0,
      audioChannels: (json['audioChannels'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  String toString() =>
      'CastMediaProbeInfo(video: $videoCodecName $profile $level '
      '${width}x$height @${frameRate}fps, bitRate: $bitRate, '
      'duration: $durationSeconds, audio: $audioCodecName '
      '$audioSampleRate Hz x$audioChannels)';
}
