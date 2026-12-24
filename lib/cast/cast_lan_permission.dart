import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Method channel backed by the iOS `CastLanPermissionChannel` Swift type.
const String castLanPermissionChannel = 'duanju/cast-lan-permission';

/// Local Network privacy authorization state (iOS privacy prompt).
///
/// Distinct from the Multicast Networking entitlement: physical SSDP
/// multicast requires both the entitlement (signed into the build) and this
/// user grant (see [CastLanCapabilities.physicalMulticastAllowed]).
enum CastLocalNetworkStatus {
  /// Prompt not answered yet, or the native side could not classify state.
  undetermined,

  /// The user allowed Local Network access (or the platform needs no prompt).
  granted,

  /// The user denied Local Network access; only manual address entry works.
  denied,
}

/// Parses the native wire value (`granted`/`denied`/`undetermined`);
/// unknown or missing values safely map to [CastLocalNetworkStatus.undetermined].
CastLocalNetworkStatus castLocalNetworkStatusFromWire(String? value) {
  switch (value) {
    case 'granted':
      return CastLocalNetworkStatus.granted;
    case 'denied':
      return CastLocalNetworkStatus.denied;
    default:
      return CastLocalNetworkStatus.undetermined;
  }
}

/// The two independent gates for physical-LAN multicast discovery on iOS.
class CastLanCapabilities {
  const CastLanCapabilities({
    required this.multicastEntitlement,
    required this.localNetwork,
  });

  /// Whether `com.apple.developer.networking.multicast` is effective in the
  /// installed build.
  final bool multicastEntitlement;

  /// Local Network privacy authorization as reported by the OS.
  final CastLocalNetworkStatus localNetwork;

  /// Physical multicast is allowed only when both gates pass. Any other
  /// combination must fall back to loopback-only discovery.
  bool get physicalMulticastAllowed =>
      multicastEntitlement && localNetwork == CastLocalNetworkStatus.granted;

  factory CastLanCapabilities.fromJson(Map<String, Object?> json) {
    return CastLanCapabilities(
      multicastEntitlement: json['multicastEntitlement'] as bool? ?? false,
      localNetwork: castLocalNetworkStatusFromWire(
        json['localNetwork'] as String?,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CastLanCapabilities &&
      other.multicastEntitlement == multicastEntitlement &&
      other.localNetwork == localNetwork;

  @override
  int get hashCode => Object.hash(multicastEntitlement, localNetwork);

  @override
  String toString() =>
      'CastLanCapabilities(multicastEntitlement: $multicastEntitlement, '
      'localNetwork: ${localNetwork.name})';

  /// Platforms without either gate (Android) always report both satisfied.
  static const CastLanCapabilities unrestricted = CastLanCapabilities(
    multicastEntitlement: true,
    localNetwork: CastLocalNetworkStatus.granted,
  );
}

/// User-facing guidance for the device-list empty state, derived from the
/// cached capability snapshot. Kept separate from [CastDiscoveryMode] so the
/// UI can explain *why* physical discovery is unavailable while the mode
/// itself stays a deterministic two-value decision.
enum CastDiscoveryGuidance {
  /// No permission-specific explanation; use the generic "no devices" copy.
  none,

  /// Local Network privacy was denied: guide the user to system Settings.
  localNetworkDenied,

  /// The privacy prompt has not been answered yet.
  localNetworkUndetermined,

  /// Local Network is granted but the build lacks the Multicast entitlement;
  /// manual address entry remains available as the no-multicast fallback.
  multicastEntitlementMissing,
}

/// Maps platform + capability snapshot to an empty-state guidance.
///
/// Non-iOS platforms have neither gate, so they always get [none]; a `null`
/// snapshot (resolution not finished) also uses the generic copy rather than
/// asserting a permission problem that has not been observed.
CastDiscoveryGuidance castDiscoveryGuidance({
  required bool isIOS,
  CastLanCapabilities? capabilities,
}) {
  if (!isIOS || capabilities == null) return CastDiscoveryGuidance.none;
  switch (capabilities.localNetwork) {
    case CastLocalNetworkStatus.denied:
      return CastDiscoveryGuidance.localNetworkDenied;
    case CastLocalNetworkStatus.undetermined:
      return CastDiscoveryGuidance.localNetworkUndetermined;
    case CastLocalNetworkStatus.granted:
      return capabilities.multicastEntitlement
          ? CastDiscoveryGuidance.none
          : CastDiscoveryGuidance.multicastEntitlementMissing;
  }
}

/// Thin Dart wrapper over the native local-network permission channel.
///
/// On non-iOS platforms neither gate exists — unicast SSDP replies and
/// multicast sends are covered by the ordinary INTERNET permission — so the
/// wrapper short-circuits to [CastLanCapabilities.unrestricted] without
/// touching the channel.
class CastLanPermission {
  CastLanPermission({MethodChannel? channel, bool? isIOS})
    : _channel = channel ?? const MethodChannel(castLanPermissionChannel),
      _isIOS = isIOS ?? Platform.isIOS;

  final MethodChannel _channel;
  final bool _isIOS;

  /// Reads the current capability snapshot. Never triggers a privacy prompt.
  Future<CastLanCapabilities> capabilities() async {
    if (!_isIOS) return CastLanCapabilities.unrestricted;
    final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
      'capabilities',
    );
    if (raw == null) {
      return const CastLanCapabilities(
        multicastEntitlement: false,
        localNetwork: CastLocalNetworkStatus.undetermined,
      );
    }
    return CastLanCapabilities.fromJson(raw.cast<String, Object?>());
  }

  /// Actively triggers the Local Network privacy prompt on first use via a
  /// link-local probe, then returns the resulting state. Repeated calls do
  /// not re-show the system prompt once the user has answered it.
  Future<CastLocalNetworkStatus> requestLocalNetwork() async {
    if (!_isIOS) return CastLocalNetworkStatus.granted;
    final raw = await _channel.invokeMethod<String>('requestLocalNetwork');
    return castLocalNetworkStatusFromWire(raw);
  }
}
