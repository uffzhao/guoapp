import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cast_device.dart';
import 'cast_protocol.dart';

/// High-level control / transport failure raised to the orchestration layer.
///
/// Protocol faults, transport timeouts and offline devices are all normalised
/// here so callers never have to handle raw socket/XML exceptions.
class DlnaControlException implements Exception {
  const DlnaControlException(this.message);
  final String message;
  @override
  String toString() => 'DlnaControlException: $message';
}

/// UPnP AVTransport transport states.
enum DlnaTransportState {
  playing,
  paused,
  stopped,
  transitioning,
  recording,
  noMediaPresent,
  unknown;

  static DlnaTransportState from(String? raw) {
    switch ((raw ?? '').trim().toUpperCase()) {
      case 'PLAYING':
        return DlnaTransportState.playing;
      case 'PAUSED_PLAYBACK':
      case 'PAUSED':
        return DlnaTransportState.paused;
      case 'STOPPED':
        return DlnaTransportState.stopped;
      case 'TRANSITIONING':
        return DlnaTransportState.transitioning;
      case 'RECORDING':
        return DlnaTransportState.recording;
      case 'NO_MEDIA_PRESENT':
        return DlnaTransportState.noMediaPresent;
      default:
        return DlnaTransportState.unknown;
    }
  }
}

/// Renderer playback position / duration snapshot.
class PositionInfo {
  const PositionInfo({required this.position, this.duration});
  final Duration position;
  final Duration? duration;

  @override
  String toString() => 'PositionInfo(position=$position, duration=$duration)';
}

/// The HTTP boundary used by [DlnaClient]. Implement it with fake responses in
/// tests; production uses [HttpSoapTransport].
abstract class SoapTransport {
  Future<String> post(
    Uri url, {
    required String soapAction,
    required String body,
    Duration timeout,
  });

  void close();
}

/// `dart:io` implementation of [SoapTransport] (one shared [HttpClient]).
class HttpSoapTransport implements SoapTransport {
  HttpSoapTransport({HttpClient? client}) : _client = client ?? HttpClient();

  final HttpClient _client;

  @override
  Future<String> post(
    Uri url, {
    required String soapAction,
    required String body,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final HttpClientRequest request;
    try {
      request = await _client.postUrl(url).timeout(timeout);
    } on Object catch (e) {
      throw DlnaControlException('connect failed: $e');
    }
    request.headers.contentType = ContentType.parse('text/xml; charset=utf-8');
    request.headers.set('SOAPAction', soapAction);
    request.headers.set('User-Agent', 'duanju/1.0');
    request.write(body);

    final HttpClientResponse response;
    try {
      response = await request.close().timeout(timeout);
    } on Object catch (e) {
      throw DlnaControlException('request failed: $e');
    }
    final text = await response.transform(utf8.decoder).join().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw DlnaControlException('HTTP ${response.statusCode} from $url');
    }
    return text;
  }

  @override
  void close() => _client.close(force: true);
}

/// Thin DLNA MediaRenderer control client (AVTransport + RenderingControl).
class DlnaClient {
  DlnaClient(
    this.device, {
    SoapTransport? transport,
    this.timeout = const Duration(seconds: 5),
  }) : _transport = transport ?? HttpSoapTransport();

  final CastDevice device;
  final Duration timeout;
  final SoapTransport _transport;

  Future<XmlElement> _invoke(
    String serviceType,
    Uri controlUrl,
    String action, [
    Map<String, String> args = const {},
  ]) async {
    final request = buildSoapRequest(
      serviceType: serviceType,
      action: action,
      args: args,
    );
    final String raw;
    try {
      raw = await _transport.post(
        controlUrl,
        soapAction: request.soapAction,
        body: request.body,
        timeout: timeout,
      );
    } on DlnaControlException {
      rethrow;
    } on DlnaProtocolException {
      rethrow;
    } on Object catch (e) {
      throw DlnaControlException('$action failed: $e');
    }
    try {
      return parseSoapResponse(raw) ??
          XmlElement('empty', const {}, const [], const []);
    } on DlnaProtocolException catch (e) {
      throw DlnaControlException(e.message);
    }
  }

  // --- AVTransport -----------------------------------------------------------

  Future<XmlElement> _avt(String action, [
    Map<String, String> args = const {},
  ]) =>
      _invoke(avTransportServiceType, device.avTransportControlUrl, action, args);

  Future<void> setUri(String uri, {String title = ''}) => _avt(
        'SetAVTransportURI',
        {
          'InstanceID': '0',
          'CurrentURI': uri,
          'CurrentURIMetaData':
              buildDidlMetadata(uri: uri, title: title.isEmpty ? '红果鉴投屏' : title),
        },
      );

  Future<void> play() => _avt('Play', const {'InstanceID': '0', 'Speed': '1'});

  Future<void> pause() => _avt('Pause', const {'InstanceID': '0'});

  Future<void> stop() => _avt('Stop', const {'InstanceID': '0'});

  Future<void> seek(Duration position) => _avt(
        'Seek',
        {
          'InstanceID': '0',
          'Unit': 'REL_TIME',
          'Target': formatRelTime(position.inMilliseconds / 1000),
        },
      );

  Future<PositionInfo> getPositionInfo() async {
    final resp = await _avt('GetPositionInfo', const {'InstanceID': '0'});
    final position = parseRelTime(resp.find('RelTime')?.text) ?? 0;
    final duration = parseRelTime(resp.find('TrackDuration')?.text);
    return PositionInfo(
      position: Duration(milliseconds: (position * 1000).round()),
      duration: duration == null
          ? null
          : Duration(milliseconds: (duration * 1000).round()),
    );
  }

  Future<DlnaTransportState> getTransportInfo() async {
    final resp = await _avt('GetTransportInfo', const {'InstanceID': '0'});
    return DlnaTransportState.from(resp.find('CurrentTransportState')?.text);
  }

  // --- RenderingControl ------------------------------------------------------

  Uri get _renderingUrl {
    final url = device.renderingControlUrl;
    if (url == null) {
      throw const DlnaControlException('device has no RenderingControl service');
    }
    return url;
  }

  Future<XmlElement> _rc(String action, Map<String, String> args) =>
      _invoke(renderingControlServiceType, _renderingUrl, action, args);

  Future<void> setVolume(int volume) => _rc('SetVolume', {
        'InstanceID': '0',
        'Channel': 'Master',
        'DesiredVolume': volume.clamp(0, 100).toString(),
      });

  Future<int> getVolume() async {
    final resp = await _rc('GetVolume', const {
      'InstanceID': '0',
      'Channel': 'Master',
    });
    return int.tryParse(resp.find('CurrentVolume')?.text ?? '') ?? 0;
  }

  Future<void> setMute(bool muted) => _rc('SetMute', {
        'InstanceID': '0',
        'Channel': 'Master',
        'DesiredMute': muted ? '1' : '0',
      });

  Future<bool> getMute() async {
    final resp = await _rc('GetMute', const {
      'InstanceID': '0',
      'Channel': 'Master',
    });
    final raw = (resp.find('CurrentMute')?.text ?? '').toLowerCase();
    return raw == '1' || raw == 'true';
  }

  void close() => _transport.close();
}
