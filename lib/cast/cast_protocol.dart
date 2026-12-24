import 'cast_device.dart';

// ---------------------------------------------------------------------------
// Time helpers (UPnP REL_TIME, `H:MM:SS[.fff]`)
// ---------------------------------------------------------------------------

/// Formats [seconds] as an UPnP `REL_TIME` target (`HH:MM:SS`).
///
/// Renderers in this project only accept whole-second `REL_TIME`, so any
/// fractional second is rounded to the nearest whole value.
String formatRelTime(num seconds) {
  if (seconds < 0) seconds = 0;
  var total = seconds.round();
  final hours = total ~/ 3600;
  total -= hours * 3600;
  final minutes = total ~/ 60;
  final secs = total - minutes * 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(hours)}:${two(minutes)}:${two(secs)}';
}

/// Parses `H:MM:SS[.fff]` (or empty / `NOT_IMPLEMENTED`) into seconds.
///
/// Returns `null` when the renderer did not report a usable time.
double? parseRelTime(String? value) {
  if (value == null) return null;
  final v = value.trim();
  if (v.isEmpty || v == 'NOT_IMPLEMENTED' || v.startsWith('-')) return null;
  final parts = v.split(':');
  if (parts.length != 3) return null;
  final hours = int.tryParse(parts[0]);
  final minutes = int.tryParse(parts[1]);
  final seconds = double.tryParse(parts[2]);
  if (hours == null || minutes == null || seconds == null) return null;
  return hours * 3600 + minutes * 60 + seconds;
}

// ---------------------------------------------------------------------------
// Minimal XML parser (no third-party dependency)
// ---------------------------------------------------------------------------

/// A tiny immutable XML element sufficient for UPnP descriptions / SOAP.
///
/// Lookups match the local name (the portion after the namespace prefix), so
/// `s:Body`, `u:Response` and unprefixed tags are all reachable by local name.
class XmlElement {
  XmlElement(this.name, this.attributes, this.children, this.textSegments);

  final String name;
  final Map<String, String> attributes;
  final List<XmlElement> children;
  final List<String> textSegments;

  String get localName => _localName(name);

  /// Concatenated, trimmed text of the whole subtree (document order).
  String get text {
    final buffer = StringBuffer();
    void collect(XmlElement node) {
      for (final segment in node.textSegments) {
        buffer.write(segment);
      }
      for (final child in node.children) {
        collect(child);
      }
    }

    collect(this);
    return buffer.toString().trim();
  }

  /// Attribute by exact or local name. Returns `null` when absent.
  String? attr(String name) {
    if (attributes.containsKey(name)) return attributes[name];
    for (final entry in attributes.entries) {
      if (_localName(entry.key) == name) return entry.value;
    }
    return null;
  }

  /// First direct child with the given local name.
  XmlElement? child(String local) {
    for (final c in children) {
      if (c.localName == local) return c;
    }
    return null;
  }

  /// All direct children with the given local name.
  List<XmlElement> childrenNamed(String local) =>
      children.where((c) => c.localName == local).toList(growable: false);

  /// First descendant (depth-first) with the given local name.
  XmlElement? find(String local) {
    for (final c in children) {
      if (c.localName == local) return c;
      final hit = c.find(local);
      if (hit != null) return hit;
    }
    return null;
  }

  /// Every descendant with the given local name, in document order.
  List<XmlElement> findAll(String local) {
    final out = <XmlElement>[];
    void walk(XmlElement node) {
      for (final c in node.children) {
        if (c.localName == local) out.add(c);
        walk(c);
      }
    }

    walk(this);
    return out;
  }
}

String _localName(String qualified) {
  final i = qualified.indexOf(':');
  return i < 0 ? qualified : qualified.substring(i + 1);
}

/// Parses a small XML document. Throws [DlnaProtocolException] on malformed
/// markup that cannot be tokenized into a root element.
XmlElement parseXml(String input) {
  final root = _XmlReader(input).read();
  if (root == null) {
    throw const DlnaProtocolException('empty or non-XML document');
  }
  return root;
}

class _XmlReader {
  _XmlReader(this.src);
  final String src;
  int _i = 0;

  XmlElement? read() {
    while (_i < src.length) {
      if (src.startsWith('<?', _i)) {
        _skipUntil('?>');
      } else if (src.startsWith('<!--', _i)) {
        _skipUntil('-->');
      } else if (src.startsWith('<!', _i)) {
        // DOCTYPE / other declarations (not CDATA, handled in text mode).
        _skipUntil('>');
      } else if (src.startsWith('<', _i)) {
        return _readElement();
      } else {
        _i++;
      }
    }
    return null;
  }

  void _skipUntil(String terminator) {
    final end = src.indexOf(terminator, _i);
    _i = end < 0 ? src.length : end + terminator.length;
  }

  XmlElement? _readElement() {
    // Positioned at '<'.
    final segments = <String>[];
    final children = <XmlElement>[];
    final headerStart = _i + 1;
    var p = headerStart;
    var inQuote = '';
    while (p < src.length) {
      final ch = src[p];
      if (inQuote.isNotEmpty) {
        if (ch == inQuote) inQuote = '';
      } else if (ch == '"' || ch == "'") {
        inQuote = ch;
      } else if (ch == '>') {
        break;
      }
      p++;
    }
    if (p >= src.length) {
      throw const DlnaProtocolException('unterminated XML tag');
    }
    final header = src.substring(headerStart, p).trim();
    _i = p + 1;
    final selfClosing = header.endsWith('/');
    final cleanHeader = selfClosing ? header.substring(0, header.length - 1).trim() : header;
    final parsedHeader = _parseTagHeader(cleanHeader);

    if (selfClosing) {
      return XmlElement(parsedHeader.name, parsedHeader.attrs, const [], const []);
    }

    while (_i < src.length) {
      if (src.startsWith('</', _i)) {
        final closeEnd = src.indexOf('>', _i);
        _i = closeEnd < 0 ? src.length : closeEnd + 1;
        break;
      } else if (src.startsWith('<!--', _i)) {
        _skipUntil('-->');
      } else if (src.startsWith('<![CDATA[', _i)) {
        final start = _i + '<![CDATA['.length;
        final end = src.indexOf(']]>', start);
        if (end < 0) {
          throw const DlnaProtocolException('unterminated CDATA');
        }
        segments.add(src.substring(start, end));
        _i = end + ']]>'.length;
      } else if (src.startsWith('<?', _i)) {
        _skipUntil('?>');
      } else if (src.startsWith('<', _i)) {
        final child = _readElement();
        if (child != null) children.add(child);
      } else {
        final next = src.indexOf('<', _i);
        final end = next < 0 ? src.length : next;
        segments.add(_decodeEntities(src.substring(_i, end)));
        _i = end;
      }
    }

    return XmlElement(parsedHeader.name, parsedHeader.attrs, children, segments);
  }

  _TagHeader _parseTagHeader(String header) {
    final nameMatch = RegExp(r'^[^\s]+').firstMatch(header);
    if (nameMatch == null) {
      throw const DlnaProtocolException('XML tag without a name');
    }
    final name = nameMatch.group(0)!;
    final attrs = <String, String>{};
    final attrRe = RegExp("""[\\w:.-]+\\s*=\\s*(?:"([^"]*)"|'([^']*)')""");
    for (final m in attrRe.allMatches(header.substring(name.length))) {
      final token = m.group(0)!;
      final eq = token.indexOf('=');
      final key = token.substring(0, eq).trim();
      final value = m.group(1) ?? m.group(2) ?? '';
      attrs[key] = _decodeEntities(value);
    }
    return _TagHeader(name, attrs);
  }
}

class _TagHeader {
  _TagHeader(this.name, this.attrs);
  final String name;
  final Map<String, String> attrs;
}

String _decodeEntities(String input) => input
    .replaceAllMapped(
      RegExp(r'&#x([0-9a-fA-F]+);'),
      (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)),
    )
    .replaceAllMapped(
      RegExp(r'&#(\d+);'),
      (m) => String.fromCharCode(int.parse(m.group(1)!)),
    )
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

/// XML-escapes text for element content / attribute values.
String xmlEscape(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

// ---------------------------------------------------------------------------
// SOAP
// ---------------------------------------------------------------------------

/// Thrown when a renderer returns a SOAP fault or an unparsable response.
class DlnaProtocolException implements Exception {
  const DlnaProtocolException(this.message);
  final String message;
  @override
  String toString() => 'DlnaProtocolException: $message';
}

class SoapRequest {
  const SoapRequest(this.soapAction, this.body);

  /// Value for the `SOAPACTION` HTTP header (already quoted).
  final String soapAction;

  /// SOAP envelope request body.
  final String body;
}

const String _soapEnvelopeNs = 'http://schemas.xmlsoap.org/soap/envelope/';
const String _soapEncoding = 'http://schemas.xmlsoap.org/soap/encoding/';

/// Builds a UPnP SOAP request envelope for [action] on [serviceType].
SoapRequest buildSoapRequest({
  required String serviceType,
  required String action,
  Map<String, String> args = const {},
}) {
  final buffer = StringBuffer()
    ..write('<?xml version="1.0" encoding="utf-8"?>')
    ..write('<s:Envelope xmlns:s="$_soapEnvelopeNs" '
        's:encodingStyle="$_soapEncoding"><s:Body>')
    ..write('<u:$action xmlns:u="${xmlEscape(serviceType)}">');
  args.forEach((key, value) {
    buffer.write('<$key>${xmlEscape(value)}</$key>');
  });
  buffer
    ..write('</u:$action>')
    ..write('</s:Body></s:Envelope>');
  return SoapRequest('"$serviceType#$action"', buffer.toString());
}

/// Extracts the response element (the direct child of `s:Body`) from a SOAP
/// response. Throws [DlnaProtocolException] when the body carries a fault.
XmlElement? parseSoapResponse(String body) {
  final envelope = parseXml(body);
  final soapBody = envelope.find('Body');
  if (soapBody == null) {
    throw const DlnaProtocolException('SOAP response missing Body');
  }
  final fault = soapBody.find('Fault');
  if (fault != null) {
    final detail = fault.find('errorDescription')?.text ??
        fault.find('faultstring')?.text ??
        fault.text;
    throw DlnaProtocolException('SOAP fault: $detail');
  }
  for (final child in soapBody.children) {
    return child;
  }
  return null;
}

/// Builds minimal DIDL-Lite metadata for a video item (required by some
/// renderers alongside `SetAVTransportURI`).
String buildDidlMetadata({
  required String uri,
  required String title,
  String className = 'object.item.videoItem',
  String protocolInfo = 'http-get:*:video/mp4:DLNA.ORG_OP=01;DLNA.ORG_CI=0',
}) {
  return '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${xmlEscape(title)}</dc:title>'
      '<upnp:class>$className</upnp:class>'
      '<res protocolInfo="$protocolInfo">${xmlEscape(uri)}</res>'
      '</item></DIDL-Lite>';
}

// ---------------------------------------------------------------------------
// SSDP
// ---------------------------------------------------------------------------

/// Builds an HTTPU `M-SEARCH` datagram for the MediaRenderer target.
///
/// [host]/[port] are echoed in the `HOST` header; for loopback self-test this
/// is `127.0.0.1:19001`, for multicast it is `239.255.255.250:1900`.
String buildMSearch({
  required String host,
  required int port,
  String st = mediaRendererDeviceType,
  int mx = 2,
}) {
  return 'M-SEARCH * HTTP/1.1\r\n'
      'HOST: $host:$port\r\n'
      'MAN: "ssdp:discover"\r\n'
      'MX: $mx\r\n'
      'ST: $st\r\n'
      'USER-AGENT: duanju/1.0\r\n'
      '\r\n';
}

/// Parses an HTTP-style SSDP datagram into a lower-cased header map.
///
/// Accepts unicast `M-SEARCH` responses (request line `HTTP/1.1 ...`) and
/// unsolicited multicast `NOTIFY` announcements (ssdp:alive/byebye), which
/// real renderers emit on the SSDP group. Our own outbound `M-SEARCH`
/// requests and other stray multicast noise return `null`.
Map<String, String>? parseSsdpHeaders(String datagram) {
  final text = datagram.trimLeft();
  final isResponse = text.startsWith('HTTP/');
  final isNotify = text.startsWith('NOTIFY ');
  if (!isResponse && !isNotify) return null;
  final headers = <String, String>{};
  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final colon = rawLine.indexOf(':');
    if (colon <= 0) continue;
    final key = rawLine.substring(0, colon).trim().toLowerCase();
    final value = rawLine.substring(colon + 1).trim();
    headers.putIfAbsent(key, () => value);
  }
  return headers;
}

// ---------------------------------------------------------------------------
// Device description
// ---------------------------------------------------------------------------

/// Parses a UPnP device description document into a [CastDevice].
///
/// Returns `null` when the device is not a `MediaRenderer:1` or has no usable
/// `AVTransport:1` control endpoint.
CastDevice? parseDeviceDescription({
  required String xml,
  required Uri location,
}) {
  final XmlElement root;
  try {
    root = parseXml(xml);
  } on DlnaProtocolException {
    return null;
  }
  final deviceNode = root.find('device');
  if (deviceNode == null) return null;

  final deviceType = deviceNode.child('deviceType')?.text ?? '';
  if (deviceType != mediaRendererDeviceType) return null;

  final udn = deviceNode.child('UDN')?.text ?? '';
  if (udn.isEmpty) return null;

  Uri? avt;
  Uri? rendering;
  for (final service in deviceNode.findAll('service')) {
    final type = service.child('serviceType')?.text ?? '';
    final control = service.child('controlURL')?.text ?? '';
    if (control.isEmpty) continue;
    final resolved = _resolveControlUrl(xml: root, location: location, control: control);
    if (resolved == null) continue;
    if (type == avTransportServiceType && avt == null) avt = resolved;
    if (type == renderingControlServiceType && rendering == null) {
      rendering = resolved;
    }
  }
  if (avt == null) return null;

  final urlBaseText = root.find('URLBase')?.text ?? '';
  final base = urlBaseText.isNotEmpty ? Uri.tryParse(urlBaseText) : null;

  return CastDevice(
    usn: '$udn::$mediaRendererDeviceType',
    udn: udn,
    friendlyName: deviceNode.child('friendlyName')?.text ?? '',
    manufacturer: deviceNode.child('manufacturer')?.text ?? '',
    modelName: deviceNode.child('modelName')?.text ?? '',
    location: location,
    baseUrl: base ?? location,
    avTransportControlUrl: avt,
    renderingControlUrl: rendering,
    deviceType: deviceType,
  );
}

Uri? _resolveControlUrl({
  required XmlElement xml,
  required Uri location,
  required String control,
}) {
  final urlBaseText = xml.find('URLBase')?.text ?? '';
  final base = urlBaseText.isNotEmpty ? Uri.tryParse(urlBaseText) : null;
  try {
    if (base != null) return base.resolve(control);
    return location.resolve(control);
  } on FormatException {
    return null;
  }
}

/// Default HTTP port used when a manually-entered address omits the port;
/// matches the on-device virtual TV's description service.
const int defaultManualRendererPort = 18080;

/// Normalizes free-form manual renderer input into an absolute UPnP device
/// description URL, letting the sender reach a renderer without SSDP/multicast
/// discovery.
///
/// Accepted forms:
///   192.168.1.10
///   192.168.1.10:8080
///   192.168.1.10:8080/description.xml
///    http://host:port/path
///
/// A bare host gets [defaultPort] and `/description.xml`; a host carrying a
/// path but no port keeps that path and gets [defaultPort]. Returns `null` for
/// blank input, interior whitespace, non-numeric/out-of-range ports,
/// unsupported schemes or a malformed authority.
Uri? parseManualDescriptionUrl(
  String? input, {
  int defaultPort = defaultManualRendererPort,
}) {
  final raw = input?.trim() ?? '';
  if (raw.isEmpty || raw.contains(RegExp(r'\s'))) return null;

  var rest = raw;
  var scheme = 'http';
  final schemeMatch =
      RegExp(r'^(https?)://', caseSensitive: false).matchAsPrefix(rest);
  if (schemeMatch != null) {
    scheme = schemeMatch.group(1)!.toLowerCase();
    rest = rest.substring(schemeMatch.end);
  } else if (rest.contains('://')) {
    return null; // Unsupported scheme (ftp://, …): renderers are plain HTTP.
  }
  if (rest.isEmpty) return null;

  final slash = rest.indexOf('/');
  final authority = slash < 0 ? rest : rest.substring(0, slash);
  var path = slash < 0 ? '' : rest.substring(slash);
  if (authority.isEmpty ||
      authority.contains('@') ||
      authority.contains('?') ||
      authority.contains('#')) {
    return null;
  }

  String host;
  int? port;
  final colon = authority.lastIndexOf(':');
  if (colon >= 0) {
    host = authority.substring(0, colon);
    final portText = authority.substring(colon + 1);
    port = int.tryParse(portText);
    if (port == null || port <= 0 || port > 0xFFFF) return null;
  } else {
    host = authority;
  }
  if (host.isEmpty) return null;

  if (path.isEmpty || path == '/') path = '/description.xml';

  try {
    return Uri(
      scheme: scheme,
      host: host,
      port: port ?? defaultPort,
      path: path,
    );
  } on Object {
    return null;
  }
}
