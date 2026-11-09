import 'dart:async';

import '../core_bridge.dart';
import '../diary_service.dart';

/// Stable user-facing text for transient cast media-resolution failures
/// (request cancellation, timeout or upstream deadline). Raw Go/English
/// error strings must never reach the cast control panel.
const String castNetworkInterruptedMessage = '网络不佳，投屏连接中断，请重试';

/// Lower-cased substrings that classify a raw bridge error as a transient
/// network interruption. Covers Go's `context canceled` /
/// `context deadline exceeded` and the proxy's `*_deadline` /
/// `*_canceled` diagnostics.
const List<String> _transientMarkers = <String>[
  'cancel',
  'deadline',
  'timeout',
  'timed out',
];

// CJK Unified Ideographs block (U+4E00–U+9FFF), checked by code unit so the
// source stays pure ASCII and curated Chinese bridge messages are recognised.
bool _containsChinese(String text) {
  for (final unit in text.codeUnits) {
    if (unit >= 0x4e00 && unit <= 0x9fff) return true;
  }
  return false;
}

/// Normalises repository/bridge failures at the cast boundary into stable
/// Chinese user-facing text. The original error is recorded in the diagnostic
/// diary only and never shown in the UI.
///
/// * Cancellation/timeout/deadline failures (Go context errors, Dart
///   [TimeoutException]) map to [castNetworkInterruptedMessage].
/// * Curated Chinese [AppFailure] messages pass through unchanged.
/// * Any other raw or unknown error maps to [fallback].
String castResolveErrorMessage(Object error, {required String fallback}) {
  final raw = error is AppFailure ? error.message : error.toString();
  final lowerCased = raw.toLowerCase();
  final isTransient = error is TimeoutException ||
      _transientMarkers.any(lowerCased.contains);
  final message = isTransient
      ? castNetworkInterruptedMessage
      : _containsChinese(raw)
            ? raw
            : fallback;
  DiaryService.add('[投屏] 播放地址获取失败：$raw → $message');
  return message;
}
