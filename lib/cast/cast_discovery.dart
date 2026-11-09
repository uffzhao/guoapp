import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'cast_device.dart';
import 'cast_protocol.dart';

/// One received SSDP datagram.
class SsdpReply {
  const SsdpReply(this.data, {this.senderAddress, this.senderPort});
  final String data;
  final InternetAddress? senderAddress;
  final int? senderPort;
}

/// A UDP destination the browser sends `M-SEARCH` to.
class SsdpTarget {
  const SsdpTarget(this.host, this.port);
  final String host;
  final int port;
}

/// Loopback virtual receiver (required) and link-local multicast (best effort).
const List<SsdpTarget> defaultSsdpTargets = [
  SsdpTarget('127.0.0.1', 19001),
  SsdpTarget('239.255.255.250', 1900),
];

/// Boundary abstraction over SSDP UDP I/O so discovery can be unit-tested.
abstract class CastSsdpTransport {
  Stream<SsdpReply> get replies;
  void search({String st, int mx});
  Future<void> dispose();
}

/// Creates the real (or a fake) SSDP transport for a discovery session.
typedef SsdpTransportFactory = Future<CastSsdpTransport> Function();

/// `dart:io` SSDP transport bound to loopback.
///
/// Loopback probes (the on-device virtual TV) are sent and received on the
/// primary socket. Link-local multicast is best effort only: without Apple's
/// Multicast Networking entitlement, an iOS multicast send fails
/// asynchronously (`EADDRNOTAVAIL`) **on the sending socket**, and that async
/// error starves the same socket of subsequent read events — which would
/// silently break loopback reply reception. Multicast therefore (a) is
/// disabled by default on iOS until real-LAN discovery adds the entitlement,
/// and (b) on other platforms is sent from an isolated throwaway socket whose
/// failures can never poison the primary receive socket.
class IoCastSsdpTransport implements CastSsdpTransport {
  IoCastSsdpTransport._(this._socket, this.targets, this._enableMulticast);

  final RawDatagramSocket _socket;
  final List<SsdpTarget> targets;
  final bool _enableMulticast;
  final StreamController<SsdpReply> _controller =
      StreamController<SsdpReply>.broadcast();
  StreamSubscription<RawSocketEvent>? _sub;

  /// Whether link-local multicast probes are emitted by this transport.
  bool get enableLinkLocalMulticast => _enableMulticast;

  int get port => _socket.port;

  static Future<IoCastSsdpTransport> create({
    List<SsdpTarget>? targets,
    RawDatagramSocket? socket,
    Stream<RawSocketEvent>? events,
    bool? enableLinkLocalMulticast,
  }) async {
    final s = socket ??
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final multicast = enableLinkLocalMulticast ?? !Platform.isIOS;
    final transport = IoCastSsdpTransport._(
        s, targets ?? defaultSsdpTargets, multicast);
    transport._wire(events ?? s);
    return transport;
  }

  static bool _isLoopbackHost(String host) =>
      host == InternetAddress.loopbackIPv4.address || host == 'localhost';

  void _wire(Stream<RawSocketEvent> events) {
    _sub = events.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = _socket.receive();
      if (datagram == null) return;
      _controller.add(
        SsdpReply(
          utf8.decode(datagram.data, allowMalformed: true),
          senderAddress: datagram.address,
          senderPort: datagram.port,
        ),
      );
    }, onError: (Object e) => _controller.addError(e));
  }

  @override
  Stream<SsdpReply> get replies => _controller.stream;

  @override
  void search({String st = mediaRendererDeviceType, int mx = 2}) {
    for (final target in targets) {
      final loopback = _isLoopbackHost(target.host);
      if (!loopback) {
        if (!_enableMulticast) continue;
        // Isolated socket: an async multicast send failure must never reach
        // the primary socket whose read events carry loopback replies.
        unawaited(_sendMulticastIsolated(target, st: st, mx: mx));
        continue;
      }
      try {
        final message = utf8.encode(buildMSearch(
          host: target.host,
          port: target.port,
          st: st,
          mx: mx,
        ));
        _socket.send(message, InternetAddress(target.host), target.port);
      } on Object {
        // Swallow: a failed probe must not break the remaining targets.
      }
    }
  }

  /// Sends one multicast M-SEARCH on a short-lived, independently bound
  /// socket. Every failure (missing entitlement, local-network denial, bad
  /// route) is swallowed here so loopback discovery stays unaffected.
  Future<void> _sendMulticastIsolated(
    SsdpTarget target, {
    required String st,
    required int mx,
  }) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? sub;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sub = socket.listen((_) {}, onError: (_) {});
      final message = utf8.encode(buildMSearch(
        host: target.host,
        port: target.port,
        st: st,
        mx: mx,
      ));
      socket.send(message, InternetAddress(target.host), target.port);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } on Object {
      // Expected without the Multicast Networking entitlement / permission.
    } finally {
      await sub?.cancel();
      socket?.close();
    }
  }

  @override
  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
    _socket.close();
    await _controller.close();
  }
}

/// Fetches a UPnP device description document over HTTP.
typedef DescriptionFetcher = Future<String> Function(Uri location);

/// `dart:io` implementation of [DescriptionFetcher].
class HttpDescriptionFetcher {
  HttpDescriptionFetcher({HttpClient? client, this.timeout = const Duration(seconds: 5)})
      : _client = client ?? HttpClient();

  final HttpClient _client;
  final Duration timeout;

  Future<String> call(Uri location) async {
    final request = await _client.getUrl(location).timeout(timeout);
    request.headers.set('User-Agent', 'duanju/1.0');
    final response = await request.close().timeout(timeout);
    final body = await response.transform(utf8.decoder).join().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('HTTP ${response.statusCode} for $location');
    }
    return body;
  }

  void close() => _client.close(force: true);
}

/// Discovers DLNA MediaRenderers via SSDP and resolves their descriptions.
///
/// Drives a [ChangeNotifier]: [devices] accumulates unique renderers while
/// [scanning] is true for [scanDuration].
class CastDiscovery extends ChangeNotifier {
  final Duration scanDuration;
  final SsdpTransportFactory _transportFactory;

  CastSsdpTransport? _ssdp;
  DescriptionFetcher? _fetch;
  HttpDescriptionFetcher? _ownedFetcher;
  StreamSubscription<SsdpReply>? _replySub;
  Timer? _window;
  Completer<void>? _windowCompleter;
  Future<void>? _startFuture;
  bool _ownsSsdp = false;

  final List<CastDevice> _devices = [];
  bool _scanning = false;
  bool _disposed = false;
  int _generation = 0;
  final Set<Uri> _seenLocations = {};

  List<CastDevice> get devices => List.unmodifiable(_devices);
  bool get scanning => _scanning;

  CastDiscovery({
    CastSsdpTransport? ssdp,
    DescriptionFetcher? fetchDescription,
    SsdpTransportFactory? transportFactory,
    this.scanDuration = const Duration(seconds: 4),
  }) : _transportFactory = transportFactory ?? IoCastSsdpTransport.create {
    // Wire injected boundaries synchronously so listeners are live before the
    // first event of the scan (real I/O is created lazily in [start]).
    if (ssdp != null) _wireSsdp(ssdp);
    if (fetchDescription != null) _fetch = fetchDescription;
  }

  void _wireSsdp(CastSsdpTransport transport) {
    _ssdp = transport;
    _replySub = transport.replies.listen(
      (reply) => unawaited(_onReply(reply)),
      onError: (_) {/* multicast noise must not break discovery */},
    );
  }

  Future<void> _ensureTransport() async {
    if (_ssdp == null) {
      final transport = await _transportFactory();
      _ownsSsdp = true;
      _wireSsdp(transport);
    }
    _fetch ??= _defaultFetch();
  }
  DescriptionFetcher _defaultFetch() {
    final fetcher = HttpDescriptionFetcher();
    _ownedFetcher = fetcher;
    return fetcher.call;
  }

  /// Starts a fresh scan window. Clears previously discovered devices.
  /// The returned future completes when the window ends (or [stop] is called).
  Future<void> start() {
    if (_scanning || _disposed) return Future.value();
    final inFlight = _startFuture;
    if (inFlight != null) return inFlight;

    _devices.clear();
    _seenLocations.clear();
    final generation = ++_generation;
    _scanning = true;
    _safeNotify();

    final run = _activateAndScan(generation).whenComplete(() {
      _startFuture = null;
    });
    _startFuture = run;
    return run;
  }

  Future<void> _activateAndScan(int generation) async {
    try {
      await _ensureTransport();
    } on Object {
      _scanning = false;
      _safeNotify();
      return;
    }
    if (generation != _generation || !_scanning || _disposed) return;
    _ssdp!.search();

    final completer = Completer<void>();
    _windowCompleter = completer;
    _window?.cancel();
    _window = Timer(scanDuration, () => _finishWindow(generation, completer));
    return completer.future;
  }

  void _finishWindow(int generation, Completer<void> completer) {
    if (identical(_windowCompleter, completer)) {
      _windowCompleter = null;
      if (generation == _generation && !_disposed) {
        _scanning = false;
        _safeNotify();
      }
    }
    if (!completer.isCompleted) completer.complete();
  }

  /// Stops an in-flight scan immediately and drops late replies.
  Future<void> stop() async {
    _generation++;
    _window?.cancel();
    _window = null;
    if (_scanning) {
      _scanning = false;
      _safeNotify();
    }
    final completer = _windowCompleter;
    _windowCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  /// Stops any current scan and starts a fresh one.
  Future<void> rescan() async {
    _devices.clear();
    _seenLocations.clear();
    await stop();
    await start();
  }

  Future<void> _onReply(SsdpReply reply) async {
    if (!_scanning || _disposed) return;
    final headers = parseSsdpHeaders(reply.data);
    if (headers == null) return;
    final locationText = headers['location'];
    if (locationText == null || locationText.isEmpty) return;
    final location = Uri.tryParse(locationText);
    if (location == null || !location.hasScheme) return;
    if (!_seenLocations.add(location)) return;

    final generation = _generation;
    try {
      final xml = await _fetch!(location);
      if (generation != _generation || !_scanning || _disposed) return;
      final device = parseDeviceDescription(xml: xml, location: location);
      if (device == null) return;
      if (_devices.any((d) => d.udn == device.udn)) return;
      _devices.add(device);
      _safeNotify();
    } on Object {
      // Unreachable / malformed descriptions are simply omitted.
    }
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _window?.cancel();
    _replySub?.cancel();
    if (_ownsSsdp) {
      unawaited(_ssdp?.dispose());
    }
    _ownedFetcher?.close();
    super.dispose();
  }
}
