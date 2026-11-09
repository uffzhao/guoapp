/// Dart side of the token-gated LAN media exit backed by the Go
/// `castLanStart/Stop/Open/Release` FFI actions (see
/// `native/core/cast_lan_exit.go`).
///
/// The exit binds `0.0.0.0` only while explicitly started and hands out one
/// random token per cast episode; a grant URL
/// (`http://<phone LAN ip>:<port>/cast/<token>/media.mp4`) reverse-proxies to
/// the exact loopback plaintext MP4 registered when the grant was opened.
/// This file only holds the FFI payload types; orchestration lives in
/// `CastService` and the repository boundary is in `core_bridge.dart`.
library;

/// Status of the running LAN exit, returned by `castLanStart`.
class CastLanEndpoint {
  const CastLanEndpoint({
    required this.port,
    required this.addresses,
    required this.url,
  });

  final int port;
  final List<String> addresses;
  final String url;

  factory CastLanEndpoint.fromJson(Map<String, dynamic> json) =>
      CastLanEndpoint(
        port: json['port'] as int? ?? 0,
        addresses: (json['addresses'] as List? ?? const [])
            .map((value) => '$value')
            .toList(),
        url: json['url'] as String? ?? '',
      );
}

/// A single token grant returned by `castLanOpen`.
class CastLanGrant {
  const CastLanGrant({required this.url, required this.token});

  /// LAN-reachable, token-gated URL to hand to the renderer.
  final String url;

  /// Opaque grant token; pass to `castLanRelease` to revoke access.
  final String token;

  factory CastLanGrant.fromJson(Map<String, dynamic> json) => CastLanGrant(
    url: json['url'] as String? ?? '',
    token: json['token'] as String? ?? '',
  );
}
