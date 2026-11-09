import 'package:duanju_app/cast/cast_lan_exit.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CastLanEndpoint', () {
    test('parses the FFI payload from castLanStart', () {
      final endpoint = CastLanEndpoint.fromJson(<String, dynamic>{
        'port': 53120,
        'addresses': <String>['192.168.1.5'],
        'url': 'http://192.168.1.5:53120',
      });

      expect(endpoint.port, 53120);
      expect(endpoint.addresses, ['192.168.1.5']);
      expect(endpoint.url, 'http://192.168.1.5:53120');
    });

    test('falls back to safe defaults for missing fields', () {
      final endpoint = CastLanEndpoint.fromJson(<String, dynamic>{});

      expect(endpoint.port, 0);
      expect(endpoint.addresses, isEmpty);
      expect(endpoint.url, isEmpty);
    });
  });

  group('CastLanGrant', () {
    test('parses the LAN url and token from castLanOpen', () {
      final grant = CastLanGrant.fromJson(<String, dynamic>{
        'url': 'http://192.168.1.5:53120/cast/abcdef/media.mp4',
        'token': 'abcdef',
      });

      expect(grant.token, 'abcdef');
      expect(grant.url, 'http://192.168.1.5:53120/cast/abcdef/media.mp4');
    });
  });
}
