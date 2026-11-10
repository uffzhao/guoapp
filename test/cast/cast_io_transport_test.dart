import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_dlna_client.dart';
import 'package:duanju_app/cast/cast_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

const _descriptionXml = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>Loopback TV</friendlyName><UDN>uuid:loop</UDN>
<serviceList><service>
<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
<controlURL>/control/avtransport</controlURL>
</service></serviceList></device></root>''';

void main() {
  group('HttpSoapTransport over loopback', () {
    late HttpServer server;
    late String? soapAction;
    late String? contentType;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        soapAction = request.headers.value('SOAPAction');
        contentType = request.headers.contentType.toString();
        if (request.uri.path == '/fault') {
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
          return;
        }
        request.response.headers.contentType = ContentType("text", "xml");
        request.response.write(
          '<s:Envelope xmlns:s="http://x"><s:Body>'
          '<u:GetVolumeResponse xmlns:u="$renderingControlServiceType">'
          '<CurrentVolume>77</CurrentVolume></u:GetVolumeResponse>'
          '</s:Body></s:Envelope>',
        );
        await request.response.close();
        expect(body, isNotEmpty);
      });
    });

    tearDown(() async => server.close(force: true));

    test('posts SOAP headers/body and parses the renderer response', () async {
      final device = CastDevice(
        usn: 'uuid:loop',
        udn: 'uuid:loop',
        friendlyName: 'Loopback TV',
        location: Uri.parse('http://127.0.0.1:${server.port}/d.xml'),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        avTransportControlUrl:
            Uri.parse('http://127.0.0.1:${server.port}/control/avtransport'),
        renderingControlUrl:
            Uri.parse('http://127.0.0.1:${server.port}/control/rendering'),
      );
      final transport = HttpSoapTransport();
      addTearDown(transport.close);
      final client = DlnaClient(device, transport: transport);

      final volume = await client.getVolume();
      expect(volume, 77);
      expect(soapAction, '"$renderingControlServiceType#GetVolume"');
      expect(contentType, contains('text/xml'));
    });

    test('raises DlnaControlException on a non-2xx status', () async {
      final transport = HttpSoapTransport();
      addTearDown(transport.close);
      await expectLater(
        transport.post(
          Uri.parse('http://127.0.0.1:${server.port}/fault'),
          soapAction: '"x#y"',
          body: '<x/>',
        ),
        throwsA(isA<DlnaControlException>()),
      );
    });
  });

  group('HttpDescriptionFetcher over loopback', () {
    late HttpServer server;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.uri.path == '/description.xml') {
          request.response.headers.contentType = ContentType("text", "xml");
          request.response.write(_descriptionXml);
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });

    tearDown(() async => server.close(force: true));

    test('fetches and parses a real renderer description', () async {
      final fetcher = HttpDescriptionFetcher();
      addTearDown(fetcher.close);
      final xml = await fetcher
          .call(Uri.parse('http://127.0.0.1:${server.port}/description.xml'));
      final device = parseDeviceDescription(
        xml: xml,
        location: Uri.parse('http://127.0.0.1:${server.port}/description.xml'),
      );
      expect(device?.friendlyName, 'Loopback TV');
    });

    test('throws on a 404', () async {
      final fetcher = HttpDescriptionFetcher();
      addTearDown(fetcher.close);
      await expectLater(
        fetcher.call(Uri.parse('http://127.0.0.1:${server.port}/missing.xml')),
        throwsA(isA<HttpException>()),
      );
    });
  });

  group('IoCastSsdpTransport over loopback UDP', () {
    test('sends M-SEARCH and receives a unicast reply; bad targets are ignored',
        () async {
      final receiver =
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(receiver.close);
      final gotSearch = Completer<Datagram>();
      late StreamSubscription sub;
      sub = receiver.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = receiver.receive();
          if (dg != null && !gotSearch.isCompleted) gotSearch.complete(dg);
        }
      });
      addTearDown(sub.cancel);

      // The invalid second target must be swallowed by the best-effort send
      // loop (an unreachable multicast route fails the same way on device).
      final transport = await IoCastSsdpTransport.create(
        targets: [
          SsdpTarget('127.0.0.1', receiver.port),
          const SsdpTarget('not-a-valid-host', 1900),
        ],
      );
      addTearDown(transport.dispose);

      final replyFuture = transport.replies.first;
      expect(transport.search, returnsNormally);

      final datagram = await gotSearch.future.timeout(const Duration(seconds: 3));
      final message = utf8.decode(datagram.data);
      expect(message, startsWith('M-SEARCH * HTTP/1.1'));
      expect(message, contains('ST: $mediaRendererDeviceType'));

      receiver.send(
        utf8.encode([
          'HTTP/1.1 200 OK',
          'ST: $mediaRendererDeviceType',
          'LOCATION: http://127.0.0.1:18080/description.xml',
          '',
          '',
        ].join('\r\n')),
        InternetAddress.loopbackIPv4,
        transport.port,
      );

      final reply = await replyFuture.timeout(const Duration(seconds: 3));
      expect(
        parseSsdpHeaders(reply.data)?['location'],
        'http://127.0.0.1:18080/description.xml',
      );
    });

    test(
        'loopback-only mode skips multicast targets while still receiving '
        'unicast replies', () async {
      final receiver =
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(receiver.close);
      final gotSearch = Completer<Datagram>();
      late StreamSubscription sub;
      sub = receiver.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = receiver.receive();
          if (dg != null && !gotSearch.isCompleted) gotSearch.complete(dg);
        }
      });
      addTearDown(sub.cancel);

      // Multicast target present but disabled (the iOS loopback self-test
      // configuration): discovery must still complete over loopback.
      final transport = await IoCastSsdpTransport.create(
        enableLinkLocalMulticast: false,
        targets: [
          SsdpTarget('127.0.0.1', receiver.port),
          const SsdpTarget('239.255.255.250', 190),
        ],
      );
      addTearDown(transport.dispose);

      final replyFuture = transport.replies.first;
      transport.search();

      final datagram = await gotSearch.future.timeout(const Duration(seconds: 3));
      expect(utf8.decode(datagram.data), startsWith('M-SEARCH * HTTP/1.1'));

      receiver.send(
        utf8.encode([
          'HTTP/1.1 200 OK',
          'ST: $mediaRendererDeviceType',
          'LOCATION: http://127.0.0.1:18080/description.xml',
          '',
          '',
        ].join('\r\n')),
        InternetAddress.loopbackIPv4,
        transport.port,
      );

      final reply = await replyFuture.timeout(const Duration(seconds: 3));
      expect(
        parseSsdpHeaders(reply.data)?['location'],
        'http://127.0.0.1:18080/description.xml',
      );
    });

    test('link-local multicast is enabled by default off iOS', () async {
      final transport = await IoCastSsdpTransport.create(targets: const []);
      addTearDown(transport.dispose);
      expect(transport.enableLinkLocalMulticast, !Platform.isIOS);
      expect(transport.bindsAnyInterface, !Platform.isIOS);
    });

    test('binds all interfaces for multicast and loopback when disabled',
        () async {
      final lan = await IoCastSsdpTransport.create(
        enableLinkLocalMulticast: true,
        targets: const [],
      );
      addTearDown(lan.dispose);
      expect(lan.bindsAnyInterface, isTrue);

      final phone = await IoCastSsdpTransport.create(
        enableLinkLocalMulticast: false,
        targets: const [],
      );
      addTearDown(phone.dispose);
      expect(phone.bindsAnyInterface, isFalse);
    });

    test('mode defaults select multicast+loopback or loopback-only targets',
        () {
      expect(
        defaultSsdpTargetsForMode(CastDiscoveryMode.physicalLan)
            .map((target) => target.host),
        ['239.255.255.250', '127.0.0.1'],
      );
      expect(
        defaultSsdpTargetsForMode(CastDiscoveryMode.loopbackOnly)
            .map((target) => target.host),
        ['127.0.0.1'],
      );
    });

    test(
        'physical mode joins the multicast group and probes both targets on '
        'the live primary socket', () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLan,
        sweepHosts: const [],
      );
      addTearDown(transport.dispose);

      expect(transport.mode, CastDiscoveryMode.physicalLan);
      expect(transport.bindsAnyInterface, isTrue);
      // Defaults come from the mode: multicast group plus loopback virtual TV.
      expect(
        transport.targets.map((target) => target.host),
        ['239.255.255.250', '127.0.0.1'],
      );
      // Group membership is required to receive unsolicited SSDP NOTIFY.
      expect(socket.joins.map((group) => group.address), [
        '239.255.255.250',
      ]);

      transport.search();

      // Both probes must share the primary socket so unicast SSDP replies can
      // arrive during the whole scan window (no throwaway socket closed
      // before the TV answers).
      expect(
        socket.sends.map((send) => send.address.address),
        ['239.255.255.250', '127.0.0.1'],
      );
    });

    test('loopback mode never joins the group nor emits multicast probes',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.loopbackOnly,
        targets: const [
          SsdpTarget('127.0.0.1', 19001),
          SsdpTarget('239.255.255.250', 1900),
        ],
      );
      addTearDown(transport.dispose);

      expect(transport.mode, CastDiscoveryMode.loopbackOnly);
      expect(transport.bindsAnyInterface, isFalse);
      expect(socket.joins, isEmpty);

      transport.search();

      expect(socket.sends, hasLength(1));
      expect(socket.sends.single.address.address, '127.0.0.1');
    });

    test('a failed joinMulticast does not break physical discovery',
        () async {
      final socket = _RecordingSsdpSocket(joinError: StateError('denied'));
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLan,
        sweepHosts: const [],
      );
      addTearDown(transport.dispose);

      // M-SEARCH unicast replies still work without group membership.
      expect(transport, isNotNull);
      transport.search();
      expect(
        socket.sends.map((send) => send.address.address),
        ['239.255.255.250', '127.0.0.1'],
      );
    });

    test(
        'unicast-sweep mode binds all interfaces, never joins the multicast '
        'group, and probes every subnet host on port 1900 plus loopback',
        () async {
      final socket = _RecordingSsdpSocket();
      const sweepHosts = ['192.168.1.10', '192.168.1.11', '192.168.1.12'];
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        sweepHosts: sweepHosts,
        sweepRepeatDelay: const Duration(seconds: 30),
      );
      addTearDown(transport.dispose);

      expect(transport.mode, CastDiscoveryMode.physicalLanUnicast);
      expect(transport.bindsAnyInterface, isTrue);
      expect(transport.enableLinkLocalMulticast, isFalse);
      expect(transport.sweepsSubnet, isTrue);
      // No multicast group membership without the Apple entitlement.
      expect(socket.joins, isEmpty);
      // The fixed target list keeps only the on-device loopback TV.
      expect(
        transport.targets.map((target) => target.host),
        ['127.0.0.1'],
      );

      transport.search();

      final destinations = socket.sends
          .map((send) => '${send.address.address}:${send.port}')
          .toList();
      // Loopback virtual TV plus a unicast M-SEARCH for every sweep host;
      // nothing is sent to the SSDP multicast group.
      expect(destinations, hasLength(4));
      expect(destinations.first, '127.0.0.1:19001');
      for (final host in sweepHosts) {
        expect(destinations, contains('$host:1900'));
      }
      expect(
        destinations,
        isNot(contains('239.255.255.250:1900')),
      );
      // Every datagram is a well-formed unicast M-SEARCH.
      final messages = socket.sentBodies;
      expect(messages.every((m) => m.startsWith('M-SEARCH * HTTP/1.1')), isTrue);
      expect(
        messages.where((m) => m.contains('ST: $mediaRendererDeviceType')),
        hasLength(4),
      );
    });

    test('multicast mode keeps group probes while also sweeping the subnet',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLan,
        sweepHosts: const ['192.168.1.20'],
        sweepRepeatDelay: const Duration(seconds: 30),
      );
      addTearDown(transport.dispose);

      expect(socket.joins.map((group) => group.address), [
        '239.255.255.250',
      ]);

      transport.search();

      expect(
        socket.sends.map((send) => '${send.address.address}:${send.port}'),
        [
          '239.255.255.250:1900',
          '127.0.0.1:19001',
          '192.168.1.20:1900',
        ],
      );
    });

    test('a second sweep round re-probes subnet hosts after the repeat delay',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        sweepHosts: const ['192.168.1.30', '192.168.1.31'],
        sweepRepeatDelay: const Duration(milliseconds: 30),
      );
      addTearDown(transport.dispose);

      transport.search();
      expect(socket.sends, hasLength(3));

      await Future<void>.delayed(const Duration(milliseconds: 90));

      // The fixed loopback probe is sent once; only sweep hosts repeat.
      expect(socket.sends, hasLength(5));
      expect(
        socket.sends
            .where((send) => send.address.address == '192.168.1.30')
            .length,
        2,
      );
    });

    test('dispose cancels the pending repeat sweep', () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        sweepHosts: const ['192.168.1.40'],
        sweepRepeatDelay: const Duration(milliseconds: 30),
      );

      transport.search();
      final countAfterFirstRound = socket.sends.length;
      await transport.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(socket.sends, hasLength(countAfterFirstRound));
    });

    test('loopback mode never sweeps even when sweep hosts are supplied',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.loopbackOnly,
        sweepHosts: const ['192.168.1.50'],
      );
      addTearDown(transport.dispose);

      expect(transport.sweepsSubnet, isFalse);
      transport.search();

      expect(socket.sends.single.address.address, '127.0.0.1');
      expect(socket.joins, isEmpty);
    });

    test('a failing LAN address provider degrades to no sweep without throwing',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        lanProvider: () async => throw StateError('iface denied'),
      );
      addTearDown(transport.dispose);

      expect(transport.sweepsSubnet, isFalse);
      expect(transport.search, returnsNormally);
      expect(socket.sends.single.address.address, '127.0.0.1');
    });

    test(
        'default provider resolves a conservative /24 sweep for a home LAN '
        'address', () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        lanProvider: () async => InternetAddress('192.168.1.7'),
        sweepRepeatDelay: const Duration(seconds: 30),
      );
      addTearDown(transport.dispose);

      expect(transport.sweepHostCount, 253);
      transport.search();
      // 253 unicast sweep probes plus the loopback virtual-TV probe.
      expect(socket.sends, hasLength(254));
      expect(
        socket.sends.map((send) => send.port).toSet(),
        {1900, 19001},
      );
    });

    test(
        'adaptive sweep expands 10/8 office addresses to /22 and reaches the '
        'adjacent /24 block', () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        // Phone 10.3.71.242, Mac fake TV 10.3.70.52 on the real office /22.
        lanProvider: () async => InternetAddress('10.3.71.242'),
        sweepRepeatDelay: const Duration(seconds: 30),
      );
      addTearDown(transport.dispose);

      // 1022 usable /22 hosts minus the phone itself.
      expect(transport.sweepHostCount, 1021);
      transport.search();
      // 1021 unicast sweep probes plus the loopback virtual-TV probe.
      expect(socket.sends, hasLength(1022));
      expect(
        socket.sends.map((send) => '${send.address.address}:${send.port}'),
        contains('10.3.70.52:1900'),
      );
      // Nothing is ever sent to the SSDP multicast group without entitlement.
      expect(
        socket.sends.map((send) => send.address.address),
        isNot(contains('239.255.255.250')),
      );
    });

    test('an injected prefix provider overrides the adaptive office policy',
        () async {
      final socket = _RecordingSsdpSocket();
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: const Stream<RawSocketEvent>.empty(),
        mode: CastDiscoveryMode.physicalLanUnicast,
        lanProvider: () async => InternetAddress('10.3.71.242'),
        // Deterministic test seam: force the classic /24 even for 10/8.
        sweepPrefixProvider: (_) => 24,
        sweepRepeatDelay: const Duration(seconds: 30),
      );
      addTearDown(transport.dispose);

      expect(transport.sweepHostCount, 253);
      expect(transport.sweepsSubnet, isTrue);
    });

    test('forwards socket stream errors onto the reply stream', () async {
      final socket =
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(socket.close);
      final events = StreamController<RawSocketEvent>();
      addTearDown(events.close);
      final transport = await IoCastSsdpTransport.create(
        socket: socket,
        events: events.stream,
        targets: const [],
      );
      addTearDown(transport.dispose);

      final error = Completer<Object>();
      final sub = transport.replies.listen(
        (_) {},
        onError: error.complete,
      );
      addTearDown(sub.cancel);

      events.addError(StateError('socket fault'));
      // A read event with no buffered datagram must be ignored safely.
      events.add(RawSocketEvent.read);

      expect(
        await error.future.timeout(const Duration(seconds: 3)),
        isA<StateError>(),
      );
    });
  });

  group('real transport lifecycle and failures', () {
    test('default discovery binds the platform SSDP socket, scans empty, '
        'and disposes', () async {
      final discovery = CastDiscovery(
        scanDuration: const Duration(milliseconds: 60),
        // Hermetic seam: the real platform socket is still bound and closed,
        // but no probe reaches ambient LAN renderers (the gitignored Mac fake
        // TV harness answers host sweeps and would otherwise make this test
        // environment-dependent).
        transportFactory: (mode) => IoCastSsdpTransport.create(
          mode: mode,
          targets: const [],
          sweepHosts: const [],
        ),
      );
      // No renderer answers the host probes, so the scan ends empty and
      // disposing releases the owned socket and HTTP client.
      await discovery.start();
      expect(discovery.scanning, isFalse);
      expect(discovery.devices, isEmpty);
      discovery.dispose();
    });

    test('unsupported URL scheme is normalised to DlnaControlException',
        () async {
      final transport = HttpSoapTransport();
      addTearDown(transport.close);
      await expectLater(
        transport.post(
          Uri.parse('ftp://127.0.0.1/x'),
          soapAction: '"a#b"',
          body: '<x/>',
        ),
        throwsA(isA<DlnaControlException>()),
      );
    });

    test('connection refused is normalised to DlnaControlException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = server.port;
      await server.close(force: true);

      final transport = HttpSoapTransport();
      addTearDown(transport.close);
      await expectLater(
        transport.post(
          Uri.parse('http://127.0.0.1:$deadPort/'),
          soapAction: '"a#b"',
          body: '<x/>',
        ),
        throwsA(isA<DlnaControlException>()),
      );
    });

    test('a renderer that never replies fails the request with a timeout',
        () async {
      // Accept the request and keep the connection open without answering,
      // modelling an offline renderer that accepted but dropped the exchange.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final subscription = server.listen((request) {
        // Drain the body so the request is fully sent, then never respond.
        request.listen((_) {});
      });
      addTearDown(subscription.cancel);

      final transport = HttpSoapTransport();
      addTearDown(transport.close);
      await expectLater(
        transport.post(
          Uri.parse('http://127.0.0.1:${server.port}/control/avtransport'),
          soapAction: '"a#b"',
          body: '<x/>',
          timeout: const Duration(milliseconds: 150),
        ),
        throwsA(isA<DlnaControlException>()),
      );
    });
  });
}

/// Records every datagram written by the transport so tests can assert which
/// destination the SSDP probes use without sending real multicast packets.
class _RecordingSsdpSocket implements RawDatagramSocket {
  _RecordingSsdpSocket({this.joinError});

  final Object? joinError;
  final List<({InternetAddress address, int port})> sends = [];
  final List<String> sentBodies = [];
  final List<InternetAddress> joins = [];

  @override
  int get port => 41900;

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    sends.add((address: address, port: port));
    sentBodies.add(utf8.decode(buffer));
    return buffer.length;
  }

  @override
  void joinMulticast(InternetAddress group, [NetworkInterface? interface]) {
    joins.add(group);
    final error = joinError;
    if (error != null) throw error;
  }

  @override
  Datagram? receive() => null;

  @override
  void close() {}

  @override
  Object noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
