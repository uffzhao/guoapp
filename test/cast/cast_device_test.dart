import 'package:duanju_app/cast/cast_device.dart';
import 'package:flutter_test/flutter_test.dart';

CastDevice _device(String base) => CastDevice(
  usn: 'uuid:tv::urn:schemas-upnp-org:device:MediaRenderer:1',
  udn: 'uuid:tv',
  friendlyName: '电视',
  location: Uri.parse('$base/description.xml'),
  baseUrl: Uri.parse(base),
  avTransportControlUrl: Uri.parse('$base/control/avtransport'),
);

void main() {
  group('CastDevice loopback classification', () {
    test('loopback hosts are reachable inside the phone', () {
      expect(_device('http://127.0.0.1:18080').isLoopback, isTrue);
      expect(_device('http://localhost:18080').isLoopback, isTrue);
      expect(_device('http://[::1]:18080').isLoopback, isTrue);
    });

    test('LAN hosts require the token-gated media exit', () {
      expect(_device('http://192.168.1.20:18080').isLoopback, isFalse);
      expect(_device('http://10.0.0.5:9197').isLoopback, isFalse);
    });
  });
}
