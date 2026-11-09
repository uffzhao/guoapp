/// UPnP device / service type URNs used by the DLNA MediaRenderer contract.
const String mediaRendererDeviceType =
    'urn:schemas-upnp-org:device:MediaRenderer:1';
const String avTransportServiceType =
    'urn:schemas-upnp-org:service:AVTransport:1';
const String renderingControlServiceType =
    'urn:schemas-upnp-org:service:RenderingControl:1';

/// A discovered DLNA/UPnP MediaRenderer device.
///
/// Immutable identity + the resolved control endpoints needed by
/// [DlnaClient]. Discovery is responsible for resolving the relative
/// `controlURL` values from the device description against the device base.
class CastDevice {
  const CastDevice({
    required this.usn,
    required this.udn,
    required this.friendlyName,
    required this.location,
    required this.baseUrl,
    required this.avTransportControlUrl,
    this.renderingControlUrl,
    this.manufacturer = '',
    this.modelName = '',
    this.deviceType = 'urn:schemas-upnp-org:device:MediaRenderer:1',
  });

  /// Unique Service Name, e.g. `uuid:xxx::urn:schemas-upnp-org:device:MediaRenderer:1`.
  final String usn;

  /// Unique Device Name, e.g. `uuid:xxx` (stable per device, used for de-dup).
  final String udn;

  final String friendlyName;
  final String manufacturer;
  final String modelName;
  final String deviceType;

  /// Absolute URL the description document was fetched from.
  final Uri location;

  /// Absolute base URL used to resolve relative control paths.
  final Uri baseUrl;

  final Uri avTransportControlUrl;
  final Uri? renderingControlUrl;

  bool get hasRenderingControl => renderingControlUrl != null;

  bool get isMediaRenderer => deviceType == mediaRendererDeviceType;

  /// Whether the renderer runs on the phone itself (loopback virtual TV) and
  /// can consume the Go proxy URL directly. A LAN renderer instead needs the
  /// token-gated media exit because loopback addresses are not reachable from
  /// another device.
  bool get isLoopback {
    final host = baseUrl.host;
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }

  @override
  bool operator ==(Object other) =>
      other is CastDevice &&
      other.udn == udn &&
      other.avTransportControlUrl == avTransportControlUrl;

  @override
  int get hashCode => Object.hash(udn, avTransportControlUrl);

  @override
  String toString() => 'CastDevice($friendlyName, $udn, $avTransportControlUrl)';
}
