import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'cast_device.dart';
import 'cast_lan_permission.dart';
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

/// SSDP probe destination for the on-phone loopback virtual TV.
const SsdpTarget loopbackSsdpTarget = SsdpTarget('127.0.0.1', 19001);

/// SSDP link-local multicast group used by physical LAN renderers.
const SsdpTarget multicastSsdpTarget = SsdpTarget('239.255.255.250', 1900);

/// SSDP discovery strategy for one scan window.
enum CastDiscoveryMode {
  /// On-phone loopback virtual TV only. No multicast packet is ever emitted:
  /// without the iOS Multicast entitlement a failed multicast send
  /// asynchronously starves the sending socket of read events (R10 lesson).
  loopbackOnly,

  /// Physical LAN discovery with multicast. The primary socket binds
  /// `0.0.0.0`, joins the SSDP multicast group to receive unsolicited NOTIFY
  /// datagrams and probes both the multicast group and loopback, so a real TV
  /// and the on-device virtual TV can coexist in the same scan window.
  /// Requires the iOS Multicast Networking entitlement plus the Local
  /// Network privacy grant; always available on Android.
  physicalLan,

  /// Physical LAN discovery without multicast: the socket still binds
  /// `0.0.0.0` but never joins the multicast group. Every host in the phone's
  /// local subnet (conservative `/24` by default, adaptive `/22` on
  /// `10.0.0.0/8` office networks, capped at `/20`) receives a unicast
  /// `M-SEARCH` on port 1900, which on iOS only needs the Local Network
  /// privacy grant (the Apple-reviewed Multicast Networking entitlement is
  /// not required). The loopback probe is kept so the on-device virtual TV
  /// stays discoverable alongside real TVs.
  physicalLanUnicast,
}

/// Whether [mode] binds the receive socket to all interfaces (`0.0.0.0`).
bool discoveryModeBindsAnyInterface(CastDiscoveryMode mode) =>
    mode != CastDiscoveryMode.loopbackOnly;

/// Whether [mode] is allowed to join/send the SSDP multicast group.
bool discoveryModeUsesMulticast(CastDiscoveryMode mode) =>
    mode == CastDiscoveryMode.physicalLan;

/// Selects the discovery mode from platform and the two iOS permission gates.
///
/// Non-iOS platforms always use [CastDiscoveryMode.physicalLan] (ordinary
/// INTERNET permission covers unicast SSDP replies). iOS selects:
/// * [CastDiscoveryMode.physicalLan] when the Multicast Networking
///   entitlement is effective *and* Local Network privacy is granted;
/// * [CastDiscoveryMode.physicalLanUnicast] when Local Network privacy is
///   granted but the build lacks the multicast entitlement — unicast subnet
///   sweeping only needs the privacy grant;
/// * [CastDiscoveryMode.loopbackOnly] for every other combination (NFR-7).
///
/// [debugOverride] is an escape hatch for debug tooling and wins over every
/// other input.
CastDiscoveryMode selectDiscoveryMode({
  required bool isIOS,
  required CastLanCapabilities capabilities,
  CastDiscoveryMode? debugOverride,
}) {
  if (debugOverride != null) return debugOverride;
  if (!isIOS) return CastDiscoveryMode.physicalLan;
  if (capabilities.physicalMulticastAllowed) {
    return CastDiscoveryMode.physicalLan;
  }
  return capabilities.localNetwork == CastLocalNetworkStatus.granted
      ? CastDiscoveryMode.physicalLanUnicast
      : CastDiscoveryMode.loopbackOnly;
}

/// Probe destinations for a [mode]. Physical modes always keep the loopback
/// probe so the on-device virtual TV stays discoverable alongside real TVs.
/// Unicast subnet sweeps are sent separately by the transport and are not
/// listed here.
List<SsdpTarget> defaultSsdpTargetsForMode(CastDiscoveryMode mode) {
  switch (mode) {
    case CastDiscoveryMode.physicalLan:
      return const [multicastSsdpTarget, loopbackSsdpTarget];
    case CastDiscoveryMode.physicalLanUnicast:
    case CastDiscoveryMode.loopbackOnly:
      return const [loopbackSsdpTarget];
  }
}

/// Provides the phone's primary LAN IPv4 address. Injectable so discovery
/// tests never depend on the host's real interfaces.
typedef LanIPv4Provider = Future<InternetAddress?> Function();

/// One OS network interface relevant to LAN source-address selection.
class LanInterfaceCandidate {
  const LanInterfaceCandidate(this.name, this.addresses);

  /// OS interface name, e.g. `en0` (iOS/macOS Wi-Fi), `wlan0` (Android).
  final String name;

  /// IPv4 addresses currently attached to the interface.
  final List<InternetAddress> addresses;
}

/// Physical Wi-Fi/Ethernet interface names: `en0..enN` on Apple platforms,
/// `wlan0..` / `eth0..` on Android.
final RegExp _physicalIfaceName = RegExp(r'^(?:en|wlan|eth)\d+$');

/// Virtual, tunnel, cellular and hotspot interfaces that must never be
/// treated as the phone's reachable LAN source address.
const List<String> _deniedIfacePrefixes = [
  'lo',
  'utun',
  'tun',
  'tap',
  'ppp',
  'pdp_ip',
  'awdl',
  'llw',
  'bridge',
  'ap',
  'rmnet',
  'dummy',
  'vlan',
  'anpi',
  'stf',
  'gif',
  'p2p',
  'vmenet',
];

bool _isUsableLanIPv4(InternetAddress address) =>
    address.type == InternetAddressType.IPv4 &&
    !address.isLoopback &&
    !address.isLinkLocal &&
    !address.isMulticast &&
    address.rawAddress.first != 0;

bool _isPrivateIPv4(InternetAddress address) {
  final raw = address.rawAddress;
  final first = raw[0];
  final second = raw[1];
  if (first == 10) return true;
  if (first == 172 && second >= 16 && second <= 31) return true;
  return first == 192 && second == 168;
}

/// Selects the phone's reachable LAN IPv4 from the OS interface list.
///
/// OS enumeration order is not meaningful for reachability: office iPhones
/// can enumerate a tunnel address (e.g. `192.168.50.21` on a `utun`
/// interface) ahead of the real Wi-Fi address on `en0`, which previously made
/// both the unicast sweep and the media-exit URL point at an unreachable
/// subnet. Ranking therefore prefers physical Wi-Fi/Ethernet interfaces,
/// then unknown-but-usable interfaces, and always skips loopback/link-local
/// and known virtual/cellular names. Within one tier an RFC1918 private
/// address wins over a public one; ties keep OS enumeration order. Returns
/// null when no usable address exists.
InternetAddress? selectPreferredLanIPv4(
  List<LanInterfaceCandidate> interfaces,
) {
  InternetAddress? tier1Private;
  InternetAddress? tier1Public;
  InternetAddress? tier2Private;
  InternetAddress? tier2Public;

  for (final interface in interfaces) {
    if (_deniedIfacePrefixes.any(interface.name.startsWith)) continue;
    final physical = _physicalIfaceName.hasMatch(interface.name);
    for (final address in interface.addresses) {
      if (!_isUsableLanIPv4(address)) continue;
      final private = _isPrivateIPv4(address);
      if (physical) {
        if (private) {
          tier1Private ??= address;
        } else {
          tier1Public ??= address;
        }
      } else if (private) {
        tier2Private ??= address;
      } else {
        tier2Public ??= address;
      }
    }
  }
  return tier1Private ?? tier1Public ?? tier2Private ?? tier2Public;
}

/// Default [LanIPv4Provider]: maps the OS interface list through the
/// reachability ranking in [selectPreferredLanIPv4]. Returns null when no
/// usable interface exists.
Future<InternetAddress?> defaultLanIPv4() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  // TEMPORARY device diagnostic for TR-20.5; remove before commit.
  debugPrint(
    '[cast-iface] ${interfaces.map((i) => '${i.name}=[${i.addresses.map((a) => a.address).join(',')}]').join(' | ')}',
  );
  final selected = selectPreferredLanIPv4(
    interfaces
        .map((i) => LanInterfaceCandidate(i.name, i.addresses))
        .toList(),
  );
  debugPrint('[cast-iface] selected=${selected?.address}');
  return selected;
}

/// Widest subnet the unicast sweep is allowed to enumerate: a /20 block holds
/// 4094 usable hosts, which caps the probe volume of one scan window even if
/// a custom prefix provider asks for something wider.
const int castSweepMinPrefixLength = 20;

/// Narrowest subnet the sweep accepts; a /30 still leaves two usable hosts.
const int castSweepMaxPrefixLength = 30;

/// Conservative default for home networks: one /24 segment, 253 probes.
const int castSweepDefaultPrefixLength = 24;

/// Office and lab networks in this project number RFC1918 `10.0.0.0/8` space
/// with /22 segments (phone `10.3.71.x`, renderer `10.3.70.x`): a /24 sweep
/// cannot cross the fourth-octet block boundary, so 10/8 addresses opt into a
/// /22 sweep. Every other range keeps the /24 default and its probe volume.
const int castSweepPrivateTenPrefixLength = 22;

/// Selects the CIDR prefix length of the unicast sweep from the phone's own
/// LAN address. Injectable via [IoCastSsdpTransport.create] so tests stay
/// deterministic without depending on the office address convention.
typedef SweepPrefixProvider = int Function(InternetAddress address);

/// Default [SweepPrefixProvider]: /22 for `10.0.0.0/8`, /24 everywhere else.
///
/// `dart:io` does not expose interface netmasks, so this is a documented
/// policy rather than an OS fact. Non-IPv4 input safely falls back to /24;
/// the enumeration itself returns no hosts for such addresses anyway.
int castSweepPrefixLength(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) {
    return castSweepDefaultPrefixLength;
  }
  final octets = address.address.split('.');
  if (octets.length != 4) return castSweepDefaultPrefixLength;
  final first = int.tryParse(octets.first);
  if (first == null || first < 0 || first > 255) {
    return castSweepDefaultPrefixLength;
  }
  return first == 10
      ? castSweepPrivateTenPrefixLength
      : castSweepDefaultPrefixLength;
}

/// Enumerates the usable unicast hosts of the IPv4 subnet containing
/// [address] for [prefixLength].
///
/// The network and broadcast addresses and the phone itself are excluded.
/// The width is clamped to [castSweepMinPrefixLength] /
/// [castSweepMaxPrefixLength] so a misconfigured provider cannot turn one
/// scan into tens of thousands of probes. When [prefixLength] is omitted the
/// adaptive [castSweepPrefixLength] policy applies. Returns an empty list for
/// non-IPv4 or malformed input.
List<String> ipv4SubnetHosts(InternetAddress address, {int? prefixLength}) {
  if (address.type != InternetAddressType.IPv4) return const [];
  final octets = address.address.split('.');
  if (octets.length != 4) return const [];
  final values = octets.map(int.tryParse).toList(growable: false);
  if (values.any((octet) => octet == null || octet < 0 || octet > 255)) {
    return const [];
  }
  var prefix = prefixLength ?? castSweepPrefixLength(address);
  if (prefix < castSweepMinPrefixLength) prefix = castSweepMinPrefixLength;
  if (prefix > castSweepMaxPrefixLength) prefix = castSweepMaxPrefixLength;

  final self = (values[0]! << 24) |
      (values[1]! << 16) |
      (values[2]! << 8) |
      values[3]!;
  final mask = prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
  final network = self & mask;
  final broadcast = network | (~mask & 0xFFFFFFFF);
  return [
    for (var candidate = network + 1; candidate < broadcast; candidate++)
      if (candidate != self) _ipv4IntToString(candidate),
  ];
}

String _ipv4IntToString(int value) =>
    '${(value >> 24) & 0xFF}.${(value >> 16) & 0xFF}.'
    '${(value >> 8) & 0xFF}.${value & 0xFF}';

/// Enumerates the usable hosts of the `/24` subnet containing [address].
///
/// Kept as an explicit-/24 wrapper around [ipv4SubnetHosts] for callers and
/// tests that rely on the classic home-network sweep; production discovery
/// uses the adaptive policy instead. The network (`.0`) and broadcast
/// (`.255`) addresses and the phone itself are excluded. Returns an empty
/// list for non-IPv4 or malformed input.
List<String> ipv4Slash24Hosts(InternetAddress address) =>
    ipv4SubnetHosts(address, prefixLength: castSweepDefaultPrefixLength);

/// Boundary abstraction over SSDP UDP I/O so discovery can be unit-tested.
abstract class CastSsdpTransport {
  Stream<SsdpReply> get replies;
  void search({String st, int mx});

  /// Discovery mode this transport was built for.
  CastDiscoveryMode get mode;
  Future<void> dispose();
}

/// Creates the real (or a fake) SSDP transport for a discovery session.
///
/// Receives the [CastDiscoveryMode] resolved from the platform permission
/// gates so the factory can choose bind address, multicast group membership
/// and probe targets.
typedef SsdpTransportFactory = Future<CastSsdpTransport> Function(
  CastDiscoveryMode mode,
);

/// `dart:io` SSDP transport.
///
/// Three coherent modes selected by [CastDiscoveryMode]:
/// * loopback (iOS self-test without any LAN grant): the primary socket
///   binds `127.0.0.1` and talks to the on-device virtual TV only.
/// * physical LAN multicast (Android, or iOS with the Multicast entitlement):
///   the primary socket binds `0.0.0.0`, joins the SSDP multicast group, and
///   emits the M-SEARCH on that same socket so renderers' unicast replies
///   arrive for the whole scan window. A short-lived probe socket would close
///   long before TVs answer within the MX window and therefore cannot be used.
/// * physical LAN unicast sweep (iOS with Local Network privacy granted but
///   no Multicast entitlement): same `0.0.0.0` socket, but no multicast group
///   join and no multicast probe; instead every host in the phone's local
///   subnet receives a unicast M-SEARCH on port 1900, which only needs the
///   Local Network privacy grant. Subnet width follows the adaptive
///   [castSweepPrefixLength] policy (/24 default, /22 on 10/8 office LANs,
///   /20 hard cap) because `dart:io` exposes no interface netmask.
///
/// In every physical mode a second sweep round is scheduled after
/// [sweepRepeatDelay] because some renderers delay their answer up to MX.
class IoCastSsdpTransport implements CastSsdpTransport {
  IoCastSsdpTransport._(
    this._socket,
    this.targets,
    this._mode,
    this._sweepHosts,
    this._sweepRepeatDelay,
  );

  final RawDatagramSocket _socket;
  final List<SsdpTarget> targets;
  final CastDiscoveryMode _mode;
  final List<String> _sweepHosts;
  final Duration _sweepRepeatDelay;
  final StreamController<SsdpReply> _controller =
      StreamController<SsdpReply>.broadcast();
  StreamSubscription<RawSocketEvent>? _sub;
  Timer? _sweepTimer;

  /// Discovery mode of this transport.
  @override
  CastDiscoveryMode get mode => _mode;

  /// Whether link-local multicast probes are emitted by this transport.
  bool get enableLinkLocalMulticast => discoveryModeUsesMulticast(_mode);

  /// Whether the receive socket is bound to all interfaces (`0.0.0.0`) for
  /// physical-LAN discovery. False for the loopback-only iOS self-test.
  bool get bindsAnyInterface => discoveryModeBindsAnyInterface(_mode);

  /// Whether unicast subnet sweep probes are emitted.
  bool get sweepsSubnet => _sweepHosts.isNotEmpty;

  /// Number of subnet hosts probed per sweep round.
  int get sweepHostCount => _sweepHosts.length;

  int get port => _socket.port;

  static Future<IoCastSsdpTransport> create({
    List<SsdpTarget>? targets,
    RawDatagramSocket? socket,
    Stream<RawSocketEvent>? events,
    bool? enableLinkLocalMulticast,
    CastDiscoveryMode? mode,
    List<String>? sweepHosts,
    LanIPv4Provider? lanProvider,
    SweepPrefixProvider? sweepPrefixProvider,
    Duration sweepRepeatDelay = const Duration(milliseconds: 1200),
  }) async {
    final CastDiscoveryMode effectiveMode = mode ??
        ((enableLinkLocalMulticast ?? !Platform.isIOS)
            ? CastDiscoveryMode.physicalLan
            : CastDiscoveryMode.loopbackOnly);
    final physical = discoveryModeBindsAnyInterface(effectiveMode);
    final bindAddress = physical
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;
    final s = socket ?? await RawDatagramSocket.bind(bindAddress, 0);
    if (discoveryModeUsesMulticast(effectiveMode)) {
      // Group membership lets the socket receive unsolicited NOTIFY
      // datagrams. Best effort: without it the unicast M-SEARCH replies still
      // arrive, so discovery must not fail on a refused join.
      try {
        s.joinMulticast(InternetAddress(multicastSsdpTarget.host));
      } on Object {
        // Ignored deliberately (restricted sandbox, missing entitlement).
      }
    }
    // The unicast sweep is a physical-only behaviour; an explicit host list
    // is a test seam, otherwise derive the subnet hosts from the phone's LAN
    // address with the adaptive /24-/22 prefix policy.
    var resolvedSweep = physical ? sweepHosts : const <String>[];
    if (physical && resolvedSweep == null) {
      resolvedSweep = await _resolveSweepHosts(
        lanProvider ?? defaultLanIPv4,
        sweepPrefixProvider ?? castSweepPrefixLength,
      );
    }
    final transport = IoCastSsdpTransport._(
      s,
      targets ?? defaultSsdpTargetsForMode(effectiveMode),
      effectiveMode,
      List<String>.unmodifiable(resolvedSweep ?? const []),
      sweepRepeatDelay,
    );
    transport._wire(events ?? s);
    return transport;
  }

  static Future<List<String>> _resolveSweepHosts(
    LanIPv4Provider provider,
    SweepPrefixProvider prefixProvider,
  ) async {
    try {
      final address = await provider();
      if (address == null) return const [];
      return ipv4SubnetHosts(
        address,
        prefixLength: prefixProvider(address),
      );
    } on Object {
      // No usable interface / denied enumeration: multicast (if enabled) and
      // loopback probes still work, so degrade to an empty sweep.
      return const [];
    }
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
      if (!_isLoopbackHost(target.host) && !enableLinkLocalMulticast) {
        continue;
      }
      try {
        final message = utf8.encode(buildMSearch(
          host: target.host,
          port: target.port,
          st: st,
          mx: mx,
        ));
        // Both loopback and multicast probes share the primary socket: in
        // physical-LAN mode it is bound to 0.0.0.0, and SSDP replies are
        // unicast back to this socket, so they must be able to arrive while
        // the scan window stays open.
        _socket.send(message, InternetAddress(target.host), target.port);
      } on Object {
        // Swallow: a failed probe (missing multicast entitlement, no route,
        // bad host) must not break the remaining targets.
      }
    }
    _sendSweep(st: st, mx: mx);
    _sweepTimer?.cancel();
    if (_sweepHosts.isNotEmpty) {
      // Some renderers answer late within the MX window: re-probe once.
      _sweepTimer = Timer(_sweepRepeatDelay, () {
        _sweepTimer = null;
        _sendSweep(st: st, mx: mx);
      });
    }
  }

  void _sendSweep({required String st, required int mx}) {
    for (final host in _sweepHosts) {
      try {
        final message = utf8.encode(buildMSearch(
          host: host,
          port: multicastSsdpTarget.port,
          st: st,
          mx: mx,
        ));
        _socket.send(
          message,
          InternetAddress(host),
          multicastSsdpTarget.port,
        );
      } on Object {
        // Per-host best effort: one unreachable address must not abort the
        // remaining sweep.
      }
    }
  }

  @override
  Future<void> dispose() async {
    _sweepTimer?.cancel();
    _sweepTimer = null;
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
  final CastLanPermission _permission;
  final bool _isIOS;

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

  /// Latest permission snapshot resolved for a scan window; null before the
  /// first resolution or after a resolution failure.
  CastLanCapabilities? _capabilities;
  bool _localNetworkPrompted = false;

  List<CastDevice> get devices => List.unmodifiable(_devices);
  bool get scanning => _scanning;

  /// Permission-specific explanation for the empty device list. Derived from
  /// the latest snapshot so the UI never asserts a gate that was not observed.
  CastDiscoveryGuidance get guidance => castDiscoveryGuidance(
        isIOS: _isIOS,
        capabilities: _capabilities,
      );

  CastDiscovery({
    CastSsdpTransport? ssdp,
    DescriptionFetcher? fetchDescription,
    SsdpTransportFactory? transportFactory,
    CastLanPermission? permission,
    bool? isIOS,
    this.scanDuration = const Duration(seconds: 4),
  })  : _transportFactory = transportFactory ??
            ((mode) => IoCastSsdpTransport.create(mode: mode)),
        _permission = permission ?? CastLanPermission(),
        _isIOS = isIOS ?? Platform.isIOS {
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

  /// Resolves the scan mode from the native permission gates.
  ///
  /// On iOS the first scan triggers the Local Network privacy prompt exactly
  /// once; rescans only re-read the snapshot so the system dialog never
  /// reappears. Any channel failure deterministically falls back to
  /// loopback-only discovery (NFR-7): the scan window must still finish
  /// without an uncaught error.
  Future<CastDiscoveryMode> _resolveMode() async {
    if (!_isIOS) {
      _capabilities = CastLanCapabilities.unrestricted;
      return CastDiscoveryMode.physicalLan;
    }
    try {
      if (!_localNetworkPrompted) {
        _localNetworkPrompted = true;
        try {
          await _permission.requestLocalNetwork();
        } on Object {
          // Prompt delivery is best effort; the capability snapshot below is
          // the authoritative gate for mode selection.
        }
      }
      final caps = await _permission.capabilities();
      _capabilities = caps;
      return selectDiscoveryMode(isIOS: true, capabilities: caps);
    } on Object {
      _capabilities = null;
      return CastDiscoveryMode.loopbackOnly;
    }
  }

  Future<void> _ensureTransport(CastDiscoveryMode mode) async {
    final existing = _ssdp;
    // Each scan window gets a fresh owned transport: a loopback-bound socket
    // cannot emit multicast if the permission mode flips between scans, and a
    // fresh socket rejoins the multicast group cleanly. Injected transports
    // are owned by the caller and reused across scans.
    if (existing != null && _ownsSsdp) {
      await _replySub?.cancel();
      unawaited(existing.dispose());
      _ssdp = null;
    }
    if (_ssdp == null) {
      final transport = await _transportFactory(mode);
      if (_disposed) {
        await transport.dispose();
        return;
      }
      _ownsSsdp = true;
      _wireSsdp(transport);
    }
    _ensureFetcher();
  }

  /// Ensures only the HTTP description fetcher exists, without binding any
  /// SSDP UDP socket. Used by manual address resolution, which never needs
  /// multicast.
  void _ensureFetcher() {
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
    final mode = await _resolveMode();
    if (generation != _generation || !_scanning || _disposed) return;
    try {
      await _ensureTransport(mode);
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

  /// Resolves a MediaRenderer directly from its device-description [location]
  /// without sending any SSDP `M-SEARCH` (and therefore without needing
  /// link-local multicast). Used by manual address entry, a fallback when
  /// multicast discovery is unavailable.
  ///
  /// The resolved device is de-duplicated by UDN against [devices] and added
  /// there as well. Throws when the description cannot be fetched; returns
  /// `null` when the document is not a usable `MediaRenderer:1`.
  Future<CastDevice?> resolveManualRenderer(Uri location) async {
    if (_disposed) return null;
    _ensureFetcher();
    final xml = await _fetch!(location);
    if (_disposed) return null;
    final device = parseDeviceDescription(xml: xml, location: location);
    if (device == null) return null;
    final existing = _devices.where((d) => d.udn == device.udn);
    if (existing.isEmpty) {
      _devices.add(device);
      _safeNotify();
      return device;
    }
    return existing.first;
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
