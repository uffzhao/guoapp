import 'dart:async';

import 'package:duanju_app/cast/cast_error_mapper.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/diary_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const fallback = '无法获取投屏播放地址';

  String map(Object error) =>
      castResolveErrorMessage(error, fallback: fallback);

  group('castResolveErrorMessage', () {
    test('maps Go context cancellation to the network message', () {
      expect(map(AppFailure('context canceled')),
          castNetworkInterruptedMessage);
    });

    test('recognises cancellation markers case-insensitively', () {
      expect(map(AppFailure('CONTEXT CANCELED')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('mdat_read:canceled')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('request was cancelled')),
          castNetworkInterruptedMessage);
    });

    test('maps deadline and timeout failures to the network message', () {
      expect(map(AppFailure('context deadline exceeded')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('head_read:deadline')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('upstream_deadline while preparing stream')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('upstream timeout')),
          castNetworkInterruptedMessage);
      expect(map(AppFailure('operation timed out')),
          castNetworkInterruptedMessage);
    });

    test('maps a Dart TimeoutException to the network message', () {
      expect(map(TimeoutException('resolve did not complete in time')),
          castNetworkInterruptedMessage);
    });

    test('keeps curated Chinese AppFailure messages untouched', () {
      const curated = '当前用户仅支持在线观看';
      expect(map(AppFailure(curated)), curated);
    });

    test('maps unknown raw English AppFailure text to the fallback', () {
      expect(map(AppFailure('boom: socket reset by peer')), fallback);
    });

    test('maps non-AppFailure English errors to the fallback', () {
      expect(map(StateError('native core returned nothing')), fallback);
    });

    test('sends the raw error to the diagnostic diary only', () {
      const probe = 'context canceled probe-issue-3';
      final message = map(AppFailure(probe));

      expect(message, castNetworkInterruptedMessage);
      expect(message, isNot(contains('probe-issue-3')));
      expect(
        DiaryService.entries.any((entry) => entry.contains(probe)),
        isTrue,
        reason: '原始错误应只进入诊断日志，不进入用户文案',
      );
    });
  });
}
