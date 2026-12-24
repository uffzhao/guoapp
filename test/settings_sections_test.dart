import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';

void main() {
  group('decoderSubtitle', () {
    test('real device keeps the original hint without emulator wording', () {
      final subtitle = decoderSubtitle(emulator: false);
      expect(subtitle, contains('有声音没画面或卡顿时可换兼容方式'));
      expect(subtitle, isNot(contains('模拟器')));
    });

    test('emulator appends a simulator-specific note before the hint', () {
      final subtitle = decoderSubtitle(emulator: true);
      expect(subtitle, contains('模拟器'));
      expect(subtitle, contains('兼容解码'));
      expect(subtitle, contains('有声音没画面或卡顿时可换兼容方式'));
    });

    test('emulator wording is only a prefix and never alters the tail', () {
      final real = decoderSubtitle(emulator: false);
      final emu = decoderSubtitle(emulator: true);
      expect(emu.endsWith(real), isTrue);
    });
  });
}
