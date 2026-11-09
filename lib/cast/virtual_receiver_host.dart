import 'package:flutter/services.dart';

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
}
