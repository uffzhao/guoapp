import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('rel-time format / parse', () {
    test('formats zero as 00:00:00', () {
      expect(formatRelTime(0), '00:00:00');
    });

    test('formats values under one hour without an hour digit overflow', () {
      expect(formatRelTime(5), '00:00:05');
      expect(formatRelTime(65), '00:01:05');
      expect(formatRelTime(3599), '00:59:59');
    });

    test('formats values at/over one hour', () {
      expect(formatRelTime(3600), '01:00:00');
      expect(formatRelTime(3661), '01:01:01');
    });

    test('rounds fractional seconds to the nearest whole second', () {
      expect(formatRelTime(10.4), '00:00:10');
      expect(formatRelTime(10.5), '00:00:11');
      expect(formatRelTime(59.6), '00:01:00');
    });

    test('parses HH:MM:SS and fractional media times back to seconds', () {
      expect(parseRelTime('00:00:00'), 0);
      expect(parseRelTime('00:01:05'), 65);
      expect(parseRelTime('01:01:01'), 3661);
      expect(parseRelTime('0:03:45.000'), closeTo(225, 1e-9));
    });

    test('returns null for empty / not-implemented media times', () {
      expect(parseRelTime(null), isNull);
      expect(parseRelTime(''), isNull);
      expect(parseRelTime('NOT_IMPLEMENTED'), isNull);
      expect(parseRelTime('-0:00:00'), isNull);
    });
  });

  group('mini xml parser', () {
    test('reads namespaced leaf text by local name', () {
      final root = parseXml(
        '<s:Envelope xmlns:s="http://x"><s:Body>'
        '<u:Resp xmlns:u="urn:svc"><CurrentVolume>42</CurrentVolume>'
        '</u:Resp></s:Body></s:Envelope>',
      );
      expect(root.find('CurrentVolume')?.text, '42');
    });

    test('decodes xml entities and flattens nested text', () {
      final root = parseXml('<a><b>Tom &amp; Jerry &lt;3&gt;</b></a>');
      expect(root.find('b')?.text, 'Tom & Jerry <3>');
    });

    test('exposes attributes and repeated children', () {
      final root = parseXml(
        '<list><item id="1"><v>a</v></item><item id="2"><v>b</v></item></list>',
      );
      final items = root.findAll('item');
      expect(items.map((e) => e.attr('id')).toList(), ['1', '2']);
      expect(items[1].find('v')?.text, 'b');
    });

    test('ignores comments, declarations and CDATA wrappers', () {
      final root = parseXml(
        '<?xml version="1.0"?><!-- a comment -->'
        '<root><name><![CDATA[红果 & 电视]]></name></root>',
      );
      expect(root.find('name')?.text, '红果 & 电视');
    });

    test('returns a named child only among direct children', () {
      final root = parseXml(
        '<root><outer><inner>x</inner></outer></root>',
      );
      expect(root.child('outer'), isNotNull);
      expect(root.child('inner'), isNull);
      expect(root.find('inner')?.text, 'x');
    });
  });

  group('soap request builder', () {
    test('builds an AVTransport Play envelope with the right action header', () {
      final req = buildSoapRequest(
        serviceType: avTransportServiceType,
        action: 'Play',
        args: const {'InstanceID': '0', 'Speed': '1'},
      );
      expect(req.soapAction, '"$avTransportServiceType#Play"');
      expect(req.body, contains('<u:Play xmlns:u="$avTransportServiceType">'));
      expect(req.body, contains('<InstanceID>0</InstanceID>'));
      expect(req.body, contains('<Speed>1</Speed>'));
    });

    test('escapes the media URI and metadata inside SetAVTransportURI', () {
      const url = 'http://127.0.0.1:8080/t/a&b=x';
      final req = buildSoapRequest(
        serviceType: avTransportServiceType,
        action: 'SetAVTransportURI',
        args: {
          'InstanceID': '0',
          'CurrentURI': url,
          'CurrentURIMetaData': buildDidlMetadata(uri: url, title: '第 1 集'),
        },
      );
      expect(req.body, contains('<CurrentURI>http://127.0.0.1:8080/t/a&amp;b=x</CurrentURI>'));
      expect(req.body, contains('&lt;dc:title&gt;第 1 集&lt;/dc:title&gt;'));
      expect(req.body, contains('object.item.videoItem'));
      expect(req.body, contains('http-get:*:video/mp4:'));
    });

    test('builds RenderingControl SetVolume with Master channel', () {
      final req = buildSoapRequest(
        serviceType: renderingControlServiceType,
        action: 'SetVolume',
        args: const {
          'InstanceID': '0',
          'Channel': 'Master',
          'DesiredVolume': '37',
        },
      );
      expect(req.soapAction, '"$renderingControlServiceType#SetVolume"');
      expect(req.body, contains('<Channel>Master</Channel>'));
      expect(req.body, contains('<DesiredVolume>37</DesiredVolume>'));
    });

    test('Seek uses REL_TIME target', () {
      final req = buildSoapRequest(
        serviceType: avTransportServiceType,
        action: 'Seek',
        args: const {
          'InstanceID': '0',
          'Unit': 'REL_TIME',
          'Target': '00:12:34',
        },
      );
      expect(req.body, contains('<Unit>REL_TIME</Unit>'));
      expect(req.body, contains('<Target>00:12:34</Target>'));
    });
  });

  group('soap response parsing', () {
    test('parses GetPositionInfo duration and relative time', () {
      final resp = parseSoapResponse(
        '<s:Envelope xmlns:s="http://x"><s:Body>'
        '<u:GetPositionInfoResponse xmlns:u="$avTransportServiceType">'
        '<Track>0</Track><TrackDuration>0:24:11.000</TrackDuration>'
        '<RelTime>00:05:00.000</RelTime></u:GetPositionInfoResponse>'
        '</s:Body></s:Envelope>',
      );
      expect(resp?.find('TrackDuration')?.text, '0:24:11.000');
      expect(resp?.find('RelTime')?.text, '00:05:00.000');
    });

    test('parses GetTransportInfo state and GetVolume value', () {
      final transport = parseSoapResponse(
        '<s:Envelope xmlns:s="http://x"><s:Body>'
        '<u:GetTransportInfoResponse xmlns:u="$avTransportServiceType">'
        '<CurrentTransportState>PAUSED</CurrentTransportState>'
        '</u:GetTransportInfoResponse></s:Body></s:Envelope>',
      );
      expect(transport?.find('CurrentTransportState')?.text, 'PAUSED');

      final volume = parseSoapResponse(
        '<s:Envelope xmlns:s="http://x"><s:Body>'
        '<u:GetVolumeResponse xmlns:u="$renderingControlServiceType">'
        '<CurrentVolume>83</CurrentVolume></u:GetVolumeResponse>'
        '</s:Body></s:Envelope>',
      );
      expect(volume?.find('CurrentVolume')?.text, '83');
    });

    test('throws a DlnaProtocolException on a SOAP fault', () {
      expect(
        () => parseSoapResponse(
          '<s:Envelope xmlns:s="http://x"><s:Body><s:Fault>'
          '<faultstring>Invalid Action</faultstring></s:Fault>'
          '</s:Body></s:Envelope>',
        ),
        throwsA(isA<DlnaProtocolException>()),
      );
    });
  });

  group('ssdp', () {
    test('builds a unicast M-SEARCH targeting the renderer st', () {
      final msg = buildMSearch(host: '127.0.0.1', port: 19001);
      expect(msg, startsWith('M-SEARCH * HTTP/1.1\r\n'));
      expect(msg, contains('HOST: 127.0.0.1:19001\r\n'));
      expect(msg, contains('MAN: "ssdp:discover"\r\n'));
      expect(msg, contains('ST: $mediaRendererDeviceType\r\n'));
      expect(msg, contains(RegExp(r'MX: \d+')));
    });

    test('extracts LOCATION from a unicast reply, header names case-insensitive', () {
      final reply = [
        'HTTP/1.1 200 OK',
        'CACHE-CONTROL: max-age=1800',
        'ST: $mediaRendererDeviceType',
        'USN: uuid:abc::$mediaRendererDeviceType',
        'LOCATION: http://127.0.0.1:18080/description.xml',
        '',
        '',
      ].join('\r\n');
      final headers = parseSsdpHeaders(reply);
      expect(headers?['location'], 'http://127.0.0.1:18080/description.xml');
      expect(headers?['usn'], 'uuid:abc::$mediaRendererDeviceType');
    });

    test('returns null for non-HTTP datagrams', () {
      expect(parseSsdpHeaders('garbage'), isNull);
    });
  });

  group('device description', () {
    const description = '''
<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <URLBase>http://127.0.0.1:18080</URLBase>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>红果鉴虚拟电视</friendlyName>
    <manufacturer>duanju</manufacturer>
    <UDN>uuid:tv-001</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <SCPDURL>/service/avtransport.xml</SCPDURL>
        <controlURL>/control/avtransport</controlURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
        <SCPDURL>/service/rendering.xml</SCPDURL>
        <controlURL>/control/rendering</controlURL>
      </service>
    </serviceList>
  </device>
</root>''';

    test('parses a MediaRenderer with resolved control URLs and identity', () {
      final device = parseDeviceDescription(
        xml: description,
        location: Uri.parse('http://127.0.0.1:18080/description.xml'),
      );
      expect(device, isNotNull);
      expect(device!.friendlyName, '红果鉴虚拟电视');
      expect(device.manufacturer, 'duanju');
      expect(device.udn, 'uuid:tv-001');
      expect(device.usn, 'uuid:tv-001::$mediaRendererDeviceType');
      expect(
        device.avTransportControlUrl.toString(),
        'http://127.0.0.1:18080/control/avtransport',
      );
      expect(
        device.renderingControlUrl.toString(),
        'http://127.0.0.1:18080/control/rendering',
      );
      expect(device.isMediaRenderer, isTrue);
    });

    test('resolves relative control URLs against the LOCATION origin when no URLBase', () {
      const noBase = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>TV</friendlyName><UDN>uuid:z</UDN>
<serviceList><service>
<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
<controlURL>ctl/avt</controlURL>
</service></serviceList></device></root>''';
      final device = parseDeviceDescription(
        xml: noBase,
        location: Uri.parse('http://127.0.0.1:18080/path/desc.xml'),
      );
      expect(
        device!.avTransportControlUrl.toString(),
        'http://127.0.0.1:18080/path/ctl/avt',
      );
      expect(device.renderingControlUrl, isNull);
    });

    test('rejects a device that is not a MediaRenderer', () {
      const mediaServer = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
<friendlyName>NAS</friendlyName><UDN>uuid:n</UDN></device></root>''';
      expect(
        parseDeviceDescription(
          xml: mediaServer,
          location: Uri.parse('http://x/desc.xml'),
        ),
        isNull,
      );
    });

    test('rejects a MediaRenderer that lacks an AVTransport service', () {
      const noAvt = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>Broken</friendlyName><UDN>uuid:b</UDN></device></root>''';
      expect(
        parseDeviceDescription(
          xml: noAvt,
          location: Uri.parse('http://x/desc.xml'),
        ),
        isNull,
      );
    });

    test('returns null for malformed XML and unresolvable control URLs', () {
      expect(
        parseDeviceDescription(
          xml: 'not xml at all',
          location: Uri.parse('http://x/desc.xml'),
        ),
        isNull,
      );
      const badControl = '''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>Bad</friendlyName><UDN>uuid:bad</UDN>
<serviceList><service>
<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
<controlURL>http://host:not-a-port/avt</controlURL>
</service></serviceList></device></root>''';
      expect(
        parseDeviceDescription(
          xml: badControl,
          location: Uri.parse('http://x/desc.xml'),
        ),
        isNull,
      );
    });
  });

  group('xml parser edge cases', () {
    test('matches attributes by local name and lists direct children', () {
      final root = parseXml(
        '<root xmlns:s="http://x"><a s:id="9">x</a><a s:id="10">y</a></root>',
      );
      final as = root.childrenNamed('a');
      expect(as.length, 2);
      expect(as.first.attr('id'), '9');
      expect(as.first.attr('s:id'), '9');
    });

    test('skips DOCTYPE, self-closing tags, inner comments and PIs', () {
      final root = parseXml(
        '<?xml version="1.0"?><!DOCTYPE root>'
        '<root><!-- lead --><self attr="v"/>'
        '<?inner pi?><name>hi</name></root>',
      );
      // The DOCTYPE must be discarded entirely; <root> is the real root.
      expect(root.name, 'root');
      expect(root.find('self')?.attr('attr'), 'v');
      expect(root.find('name')?.text, 'hi');
    });

    test('skips bracketed declarations before the root element', () {
      final root = parseXml('<![IGNORE[dropped]]><root>ok</root>');
      expect(root.name, 'root');
      expect(root.text, 'ok');
    });

    test('decodes decimal and hex numeric entities', () {
      final root = parseXml('<a>&#65;&#x42;</a>');
      expect(root.text, 'AB');
    });

    test('protocol exception carries a readable message', () {
      expect(const DlnaProtocolException('boom').toString(), contains('boom'));
    });
  });

  group('soap fault edge cases', () {
    test('falls back to fault text without a faultstring', () {
      expect(
        () => parseSoapResponse(
          '<s:Envelope xmlns:s="http://x"><s:Body><s:Fault>'
          '<something>generic</something></s:Fault></s:Body></s:Envelope>',
        ),
        throwsA(
          isA<DlnaProtocolException>().having((e) => e.message, 'message',
              contains('generic')),
        ),
      );
    });

    test('throws when the response has no Body', () {
      expect(
        () => parseSoapResponse(
          '<s:Envelope xmlns:s="http://x"></s:Envelope>',
        ),
        throwsA(isA<DlnaProtocolException>()),
      );
    });
  });

  group('manual renderer description url', () {
    Uri? norm(String? input, {int defaultPort = 18080}) =>
        parseManualDescriptionUrl(input, defaultPort: defaultPort);

    test('bare host uses the default port and description path', () {
      expect(
        norm('192.168.1.10')?.toString(),
        'http://192.168.1.10:18080/description.xml',
      );
      // Surrounding whitespace is trimmed.
      expect(
        norm('  127.0.0.1  ')?.toString(),
        'http://127.0.0.1:18080/description.xml',
      );
    });

    test('host with a port keeps the port and adds the description path', () {
      expect(
        norm('192.168.1.10:52235')?.toString(),
        'http://192.168.1.10:52235/description.xml',
      );
    });

    test('explicit description path is preserved', () {
      expect(
        norm('192.168.1.10:52235/dmr_description.xml')?.toString(),
        'http://192.168.1.10:52235/dmr_description.xml',
      );
      expect(
        norm('192.168.1.10/rootDesc.xml')?.toString(),
        'http://192.168.1.10:18080/rootDesc.xml',
      );
    });

    test('an explicit http/https scheme is honoured', () {
      expect(
        norm('http://192.168.1.10:9197/description.xml')?.toString(),
        'http://192.168.1.10:9197/description.xml',
      );
      expect(
        norm('https://tv.local:8443/d.xml')?.toString(),
        'https://tv.local:8443/d.xml',
      );
    });

    test('a bare host with a custom default port uses that port', () {
      expect(
        norm('10.0.0.5', defaultPort: 8080)?.toString(),
        'http://10.0.0.5:8080/description.xml',
      );
    });

    test('returns null for blank or whitespace input', () {
      expect(norm(null), isNull);
      expect(norm(''), isNull);
      expect(norm('   '), isNull);
    });

    test('returns null when the input contains interior whitespace', () {
      expect(norm('192.168.1.10 :8080'), isNull);
      expect(norm('not an address'), isNull);
    });

    test('returns null for a non-numeric or out-of-range port', () {
      expect(norm('192.168.1.10:abc'), isNull);
      expect(norm('192.168.1.10:0'), isNull);
      expect(norm('192.168.1.10:70000'), isNull);
      expect(norm('192.168.1.10:-1'), isNull);
    });

    test('returns null for unsupported schemes or malformed authority', () {
      expect(norm('ftp://192.168.1.10/x.xml'), isNull);
      expect(norm(':8080/description.xml'), isNull);
    });
  });
}
