import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:duanju_app/cast/cast_device.dart';
import 'package:duanju_app/cast/cast_discovery.dart';
import 'package:duanju_app/cast/cast_lan_permission.dart';
import 'package:duanju_app/cast/cast_service.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/cast/cast_sheets.dart';

/// End-to-end DLNA discovery regression for the iOS simulator.
///
/// The simulator shares the host network stack and reaches a host-side mock
/// renderer through the always-on loopback SSDP probe (`127.0.0.1:19001`), so
/// this test deterministically exercises the real production cast sheet,
/// SSDP transport and UPnP description parsing without a physical TV.
///
/// Run the bundled fixture and runner instead of invoking `flutter test`
/// directly:
///
///   scripts/run_cast_discovery_sim_test.sh
///
/// All knobs are compile-time `--dart-define` values so the same test can target
/// a different renderer (for example a real TV) or act as a fixture-free smoke
/// test:
///
///   GUO_MOCK_UDN            target UDN to assert (default: GuoMock fixture)
///   GUO_MOCK_NAME           expected friendly name; empty skips name checks
///   GUO_EXPECT_CONTROL_PATH expected AVTransport control path; empty skips
///   GUO_SCAN_SECONDS        discovery scan window (default 6)
///   GUO_WAIT_SECONDS        max wait for the target to appear (default 15)
///   GUO_HOLD_SECONDS        extra time to keep the sheet on screen, used for
///                           manual screenshots (default 0 = exit promptly)
///   GUO_REQUIRE_TARGET      fail when the target is absent (default true)
class CastDiscoveryRegressionConfig {
  const CastDiscoveryRegressionConfig._();

  static const String targetUdn = String.fromEnvironment(
    'GUO_MOCK_UDN',
    defaultValue: 'uuid:guo-mock-renderer-0001-5eeda1',
  );

  static const String targetName = String.fromEnvironment(
    'GUO_MOCK_NAME',
    defaultValue: 'GuoMock TV (Sim)',
  );

  static const String expectedControlPath = String.fromEnvironment(
    'GUO_EXPECT_CONTROL_PATH',
    defaultValue: '/AVTransport/control',
  );

  static const int scanSeconds = int.fromEnvironment(
    'GUO_SCAN_SECONDS',
    defaultValue: 6,
  );

  static const int waitSeconds = int.fromEnvironment(
    'GUO_WAIT_SECONDS',
    defaultValue: 15,
  );

  static const int holdSeconds = int.fromEnvironment(
    'GUO_HOLD_SECONDS',
    defaultValue: 0,
  );

  static const bool requireTarget = bool.fromEnvironment(
    'GUO_REQUIRE_TARGET',
    defaultValue: true,
  );

  static Duration get scanDuration => Duration(seconds: scanSeconds);
  static Duration get waitBudget => Duration(seconds: waitSeconds);
  static Duration get holdDuration => Duration(seconds: holdSeconds);

  /// Overall test timeout: scan + target wait + optional screenshot hold plus
  /// headroom for framework/build scheduling.
  static Duration get testTimeout =>
      Duration(seconds: scanSeconds + waitSeconds + holdSeconds + 90);
}

/// Minimal repository stand-in: the device sheet only lists/displays devices;
/// repository methods are touched only when a cast connection is attempted.
class _FakeRepository implements AppRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('cast sheet discovers the configured DLNA renderer over SSDP', (
    tester,
  ) async {
    // Report the real iOS permission/entitlement gate as observed inside the
    // simulator. A missing channel in a bare harness is logged, not fatal.
    try {
      final caps = await CastLanPermission().capabilities();
      debugPrint('CAST_REGRESSION_CAPABILITIES $caps');
    } on Object catch (error) {
      debugPrint('CAST_REGRESSION_CAPABILITIES_UNAVAILABLE $error');
    }

    final discovery = CastDiscovery(
      scanDuration: CastDiscoveryRegressionConfig.scanDuration,
    );
    final cast = CastService(
      repository: _FakeRepository(),
      discovery: discovery,
    );
    addTearDown(cast.dispose);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFFFF6B5E),
            brightness: Brightness.dark,
          ),
          useMaterial3: true,
        ),
        home: Scaffold(
          appBar: AppBar(title: const Text('Cast discovery regression')),
          body: Center(
            child: Builder(
              builder: (context) => ElevatedButton(
                key: const ValueKey('open-cast-sheet'),
                onPressed: () {
                  unawaited(
                    showCastDeviceSheet(
                      context,
                      cast: cast,
                      media: CastMedia(
                        plan: const PlaybackPlan(
                          url: 'http://example.invalid/a.mp4',
                        ),
                        drama: const Drama(
                          id: 'cast-discovery-regression',
                          source: 'hongguo',
                          title: 'Cast discovery regression',
                        ),
                        episodes: const [],
                        index: 0,
                      ),
                    ),
                  );
                },
                child: const Text('Open cast sheet'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('open-cast-sheet')));
    // Let the bottom sheet entrance animation settle.
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // Poll the discovery model (authoritative) while pumping frames so the
    // production sheet rebuilds as devices arrive.
    final stopwatch = Stopwatch()..start();
    CastDevice? target;
    while (stopwatch.elapsed < CastDiscoveryRegressionConfig.waitBudget) {
      await tester.pump(const Duration(milliseconds: 250));
      for (final device in discovery.devices) {
        if (device.udn == CastDiscoveryRegressionConfig.targetUdn) {
          target = device;
          break;
        }
      }
      if (target != null) break;
    }

    final deviceSummary = discovery.devices
        .map((d) => '${d.friendlyName}|${d.location}|${d.udn}')
        .toList();
    debugPrint(
      'CAST_REGRESSION_FOUND=${target != null} '
      'targetUdn=${CastDiscoveryRegressionConfig.targetUdn} devices=$deviceSummary',
    );

    if (CastDiscoveryRegressionConfig.requireTarget) {
      expect(
        target,
        isNotNull,
        reason:
            'expected renderer ${CastDiscoveryRegressionConfig.targetUdn} to be discovered '
            'within ${CastDiscoveryRegressionConfig.waitSeconds}s; got $deviceSummary',
      );
    }

    if (target != null) {
      expect(target.udn, CastDiscoveryRegressionConfig.targetUdn);
      if (CastDiscoveryRegressionConfig.targetName.isNotEmpty) {
        expect(target.friendlyName, CastDiscoveryRegressionConfig.targetName);
        // The same name must be rendered by the real production sheet.
        expect(
          find.text(CastDiscoveryRegressionConfig.targetName),
          findsWidgets,
        );
      }
      if (CastDiscoveryRegressionConfig.expectedControlPath.isNotEmpty) {
        expect(
          target.avTransportControlUrl.path,
          CastDiscoveryRegressionConfig.expectedControlPath,
        );
      }
    }

    // Optional screenshot hold; default is zero so CI runs exit promptly.
    if (CastDiscoveryRegressionConfig.holdSeconds > 0) {
      final frames =
          CastDiscoveryRegressionConfig.holdSeconds * 4; // 250ms per frame
      for (var i = 0; i < frames; i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
    }
  }, timeout: Timeout(CastDiscoveryRegressionConfig.testTimeout));
}
