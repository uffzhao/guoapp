import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/resource_settings_editor.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/cast/virtual_tv_debug_page.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeRepository repository;

  Widget diagnosticsHost(
    LocalStore store,
    ResourceSettingsEditor editor, {
    void Function(String title, WidgetBuilder body)? onOpen,
  }) => MaterialApp(
    home: Scaffold(
      body: AppScope(
        repository: repository,
        child: SettingsSection(
          group: SettingsGroup.diagnostics,
          store: store,
          editor: editor,
          open: onOpen ?? (_, _) {},
        ),
      ),
    ),
  );

  setUp(() => repository = FakeRepository());

  testWidgets('iOS diagnostics exposes the virtual TV debug entry',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      final store = await openStore();
      final editor = ResourceSettingsEditor(repository, store);
      String? openedTitle;
      WidgetBuilder? openedBody;

      await tester.pumpWidget(
        diagnosticsHost(
          store,
          editor,
          onOpen: (title, body) {
            openedTitle = title;
            openedBody = body;
          },
        ),
      );

      final tile = find.text('投屏虚拟电视（调试）');
      expect(tile, findsOneWidget);

      await tester.tap(tile);

      expect(openedTitle, '投屏虚拟电视');
      expect(openedBody, isNotNull);
      // Build (without mounting) to assert the subpage type without touching
      // the iOS method/event channels.
      final page = openedBody!(
        tester.element(find.byType(SettingsSection)),
      );
      expect(page, isA<VirtualTvDebugPage>());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('non-iOS diagnostics hides the virtual TV debug entry',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final store = await openStore();
      final editor = ResourceSettingsEditor(repository, store);

      await tester.pumpWidget(diagnosticsHost(store, editor));

      expect(find.text('投屏虚拟电视（调试）'), findsNothing);
      // The regular diagnostics entry stays available.
      expect(find.text('播放调试日记'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
