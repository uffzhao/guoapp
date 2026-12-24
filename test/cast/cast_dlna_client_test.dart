import 'dart:async';

import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_dlna_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordedCall {
  _RecordedCall(this.url, this.soapAction, this.body);
  final Uri url;
  final String soapAction;
  final String body;
}

class _FakeSoapTransport implements SoapTransport {
  final List<_RecordedCall> calls = [];
  String response = '';
  Object? errorToThrow;

  @override
  Future<String> post(
    Uri url, {
    required String soapAction,
    required String body,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    calls.add(_RecordedCall(url, soapAction, body));
    if (errorToThrow != null) throw errorToThrow!;
    return response;
  }

  @override
  void close() {}
}

String _envelope(String serviceType, String action, String inner) =>
    '<s:Envelope xmlns:s="http://x"><s:Body>'
    '<u:${action}Response xmlns:u="$serviceType">$inner'
    '</u:${action}Response></s:Body></s:Envelope>';

CastDevice get _device => CastDevice(
      usn: 'uuid:tv::$mediaRendererDeviceType',
      udn: 'uuid:tv',
      friendlyName: '红果鉴虚拟电视',
      location: Uri.parse('http://127.0.0.1:18080/description.xml'),
      baseUrl: Uri.parse('http://127.0.0.1:18080'),
      avTransportControlUrl: Uri.parse('http://127.0.0.1:18080/control/avtransport'),
      renderingControlUrl: Uri.parse('http://127.0.0.1:18080/control/rendering'),
    );

void main() {
  late _FakeSoapTransport soap;
  late DlnaClient client;

  setUp(() {
    soap = _FakeSoapTransport();
    client = DlnaClient(_device, transport: soap);
  });

  test('setUri posts SetAVTransportURI with metadata to the AVTransport url', () async {
    soap.response = _envelope(avTransportServiceType, 'SetAVTransportURI', '');
    await client.setUri('http://127.0.0.1:9/sess/a.mp4', title: '第1集');

    expect(soap.calls.single.url, client.device.avTransportControlUrl);
    expect(
      soap.calls.single.soapAction,
      '"$avTransportServiceType#SetAVTransportURI"',
    );
    expect(soap.calls.single.body, contains('<u:SetAVTransportURI'));
    expect(soap.calls.single.body, contains('<CurrentURI>http://127.0.0.1:9/sess/a.mp4</CurrentURI>'));
    expect(soap.calls.single.body, contains('<InstanceID>0</InstanceID>'));
    expect(soap.calls.single.body, contains('object.item.videoItem'));
  });

  test('play posts Speed=1 and pause posts no extra args', () async {
    soap.response = _envelope(avTransportServiceType, 'Play', '');
    await client.play();
    expect(soap.calls.last.soapAction, '"$avTransportServiceType#Play"');
    expect(soap.calls.last.body, contains('<Speed>1</Speed>'));

    soap.response = _envelope(avTransportServiceType, 'Pause', '');
    await client.pause();
    expect(soap.calls.last.soapAction, '"$avTransportServiceType#Pause"');
    expect(soap.calls.last.body, isNot(contains('<Speed>')));
  });

  test('stop posts the Stop action', () async {
    soap.response = _envelope(avTransportServiceType, 'Stop', '');
    await client.stop();
    expect(soap.calls.last.soapAction, '"$avTransportServiceType#Stop"');
  });

  test('seek posts REL_TIME formatted target', () async {
    soap.response = _envelope(avTransportServiceType, 'Seek', '');
    await client.seek(const Duration(seconds: 125));
    expect(soap.calls.last.soapAction, '"$avTransportServiceType#Seek"');
    expect(soap.calls.last.body, contains('<Unit>REL_TIME</Unit>'));
    expect(soap.calls.last.body, contains('<Target>00:02:05</Target>'));
  });

  test('setVolume clamps and posts Master DesiredVolume to RenderingControl', () async {
    soap.response = _envelope(renderingControlServiceType, 'SetVolume', '');
    await client.setVolume(140);
    expect(soap.calls.last.url, client.device.renderingControlUrl);
    expect(
      soap.calls.last.soapAction,
      '"$renderingControlServiceType#SetVolume"',
    );
    expect(soap.calls.last.body, contains('<Channel>Master</Channel>'));
    expect(soap.calls.last.body, contains('<DesiredVolume>100</DesiredVolume>'));
  });

  test('setVolume throws when the device has no RenderingControl service', () async {
    final noRendering = CastDevice(
      usn: 'uuid:x',
      udn: 'uuid:x',
      friendlyName: 'x',
      location: Uri.parse('http://x/d'),
      baseUrl: Uri.parse('http://x'),
      avTransportControlUrl: Uri.parse('http://x/avt'),
    );
    final c = DlnaClient(noRendering, transport: soap);
    expect(() => c.setVolume(50), throwsA(isA<DlnaControlException>()));
  });

  test('getVolume parses CurrentVolume', () async {
    soap.response =
        _envelope(renderingControlServiceType, 'GetVolume', '<CurrentVolume>77</CurrentVolume>');
    final volume = await client.getVolume();
    expect(volume, 77);
    expect(soap.calls.last.body, contains('<Channel>Master</Channel>'));
  });

  test('setMute/getMute map Master boolean mute', () async {
    soap.response = _envelope(renderingControlServiceType, 'SetMute', '');
    await client.setMute(true);
    expect(soap.calls.last.body, contains('<DesiredMute>1</DesiredMute>'));

    soap.response =
        _envelope(renderingControlServiceType, 'GetMute', '<CurrentMute>1</CurrentMute>');
    expect(await client.getMute(), isTrue);
  });

  test('getTransportInfo maps renderer state strings', () async {
    for (final entry in const {
      'PLAYING': DlnaTransportState.playing,
      'PAUSED': DlnaTransportState.paused,
      'STOPPED': DlnaTransportState.stopped,
      'TRANSITIONING': DlnaTransportState.transitioning,
      'WEIRD': DlnaTransportState.unknown,
    }.entries) {
      soap.response = _envelope(
        avTransportServiceType,
        'GetTransportInfo',
        '<CurrentTransportState>${entry.key}</CurrentTransportState>',
      );
      expect(await client.getTransportInfo(), entry.value);
    }
  });

  test('getPositionInfo parses position and duration', () async {
    soap.response = _envelope(
      avTransportServiceType,
      'GetPositionInfo',
      '<TrackDuration>0:24:11.000</TrackDuration><RelTime>00:05:00.500</RelTime>',
    );
    final info = await client.getPositionInfo();
    expect(info.position, const Duration(seconds: 300, milliseconds: 500));
    expect(info.duration, const Duration(minutes: 24, seconds: 11));
  });

  test('getPositionInfo tolerates a missing duration', () async {
    soap.response = _envelope(
      avTransportServiceType,
      'GetPositionInfo',
      '<TrackDuration>NOT_IMPLEMENTED</TrackDuration><RelTime>00:00:10</RelTime>',
    );
    final info = await client.getPositionInfo();
    expect(info.position, const Duration(seconds: 10));
    expect(info.duration, isNull);
  });

  test('a SOAP fault surfaces as a DlnaControlException', () async {
    soap.response = '<s:Envelope xmlns:s="http://x"><s:Body><s:Fault>'
        '<faultstring>Seek out of range</faultstring></s:Fault></s:Body></s:Envelope>';
    expect(
      () => client.play(),
      throwsA(
        isA<DlnaControlException>().having((e) => e.message, 'message', contains('Seek')),
      ),
    );
  });

  test('a transport failure surfaces as a DlnaControlException without leaking', () async {
    soap.errorToThrow = TimeoutException('slow');
    expect(() => client.play(), throwsA(isA<DlnaControlException>()));
  });

  test('empty SOAP bodies and value objects are handled gracefully', () async {
    // A void response with an empty Body must not throw (line-level parse null).
    soap.response =
        '<s:Envelope xmlns:s="http://x"><s:Body></s:Body></s:Envelope>';
    await expectLater(client.play(), completes);

    soap.response = _envelope(
      avTransportServiceType,
      'GetPositionInfo',
      '<TrackDuration>0:00:05</TrackDuration><RelTime>00:00:01</RelTime>',
    );
    final info = await client.getPositionInfo();
    expect(info.toString(), contains('position='));
  });

  test('exception string and device identity helpers are readable', () {
    expect(
      const DlnaControlException('nope').toString(),
      'DlnaControlException: nope',
    );
    final a = _device;
    final same = CastDevice(
      usn: 'other-usn',
      udn: 'uuid:tv',
      friendlyName: 'other name',
      location: Uri.parse('http://x'),
      baseUrl: Uri.parse('http://x'),
      avTransportControlUrl: a.avTransportControlUrl,
    );
    expect(a == same, isTrue);
    expect(a.hashCode, same.hashCode);
    expect(a.toString(), contains('红果鉴虚拟电视'));
    expect(a.hasRenderingControl, isTrue);
    expect(a.isMediaRenderer, isTrue);

    final noRendering = CastDevice(
      usn: 'uuid:n',
      udn: 'uuid:n',
      friendlyName: 'n',
      location: Uri.parse('http://x'),
      baseUrl: Uri.parse('http://x'),
      avTransportControlUrl: Uri.parse('http://x/avt'),
      deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:2',
    );
    expect(noRendering.hasRenderingControl, isFalse);
    expect(noRendering.isMediaRenderer, isFalse);
    expect(a == noRendering, isFalse);
  });

  test('default constructor wires the real HTTP transport and closes', () {
    final c = DlnaClient(_device);
    c.close();
  });
}
