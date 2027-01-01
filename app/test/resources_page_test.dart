import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/resources_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';
import 'package:unum_app/src/widgets.dart' show Section;

import 'capture_fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  Future<DemoSession> open(WidgetTester t, {bool admin = true, String language = 'en'}) async {
    final session = DemoSession('settings.resources', '/settings/resources', AppStage.ready);
    if (!admin) {
      session.backend.resources['/api/me'] =
          (session.backend.resources['/api/admin/users'] as List).last as Object;
    }
    final l = lookupAppLocalizations(Locale(language));
    expect(
      SettingsCategoryList(
        session: session,
        account: await session.api.me(),
        query: l.resourcesTitle,
      ).matches(SettingsCategory.resources, l),
      admin,
    );
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(Locale(language)),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    return session;
  }

  Editing editor(WidgetTester t) => t.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing;
  final heap = find.byKey(const ValueKey('heapMiB'));
  testWidgets('non-admin deep link redirects to account', (t) async {
    await open(t, admin: false);
    expect(find.byType(ResourceSettings), findsNothing);
    expect(find.byType(AccountSettings), findsOneWidget);
  });
  testWidgets('restore is a draft; validate range, save all values, preserve failed edits', (t) async {
    t.view.physicalSize = const Size(1280, 1400);
    t.view.devicePixelRatio = 1;
    final session = await open(t);
    expect(editor(t).onSave, isNull);
    await t.tap(find.text('Restore defaults'));
    await t.pumpAndSettle();
    expect(editor(t).dirty, isTrue);
    expect((await session.api.adminResources()).settings.first.value, 512);
    for (final invalid in ['0', '4097', '1.2', '']) {
      await t.enterText(heap, invalid);
      await t.pump();
      expect(editor(t).onSave, isNull);
    }
    await t.enterText(heap, '32');
    expect(find.byKey(const ValueKey('sqlCalls')), findsNothing);
    expect(find.byKey(const ValueKey('sqlMillis')), findsNothing);
    await t.enterText(find.byKey(const ValueKey('dataCalls')), '0');
    await t.pump();
    session.backend.gate.arm(NextResult.serverError);
    editor(t).onSave!();
    await t.pumpAndSettle();
    expect(find.byType(SettingsErrorState), findsOneWidget);
    expect(editor(t).dirty, isTrue);
    editor(t).onSave!();
    await t.pumpAndSettle();
    expect(editor(t).dirty, isFalse);
    final saved = await session.api.adminResources();
    expect(saved.revision, 2);
    expect(saved.settings.first.value, 32);
    expect(saved.settings.firstWhere((s) => s.key == 'dataCalls').value, 0);
    expect(find.text('TOOL_CALL_LIMIT'), findsOneWidget);
    expect(find.text('RUNTIME_BUSY'), findsOneWidget);
  });
  testWidgets('new limits require positive values and save without changing the catalog', (t) async {
    final session = await open(t);
    final before = await session.api.adminResources();
    final defaults = {for (final s in before.settings) s.key: s.defaultValue};
    expect(defaults.keys, isNot(contains('sqlCalls')));
    expect(defaults.keys, isNot(contains('sqlMillis')));
    expect(defaults, containsPair('dataCalls', 0));
    expect(defaults, containsPair('toolCalls', 256));
    const limits = {
      'fetchSeconds': 20,
      'connectSeconds': 5,
      'browserTabs': 12,
      'browserWaitSeconds': 30,
      'toolResponseMiB': 8,
      'toolTotalMiB': 64,
      'fetchStreams': 8,
      'readIdleSeconds': 30,
      'writeIdleSeconds': 30,
      'bridgeIdleSeconds': 120,
    };
    expect(before.settings, hasLength(17));
    expect(before.settings[12], (
      key: 'fetchStreams',
      value: 8,
      defaultValue: 8,
      min: 1,
      max: 9007199254740991,
      unit: 'count',
    ));
    final streams = find.byKey(const ValueKey('fetchStreams'));
    await t.enterText(streams, '9007199254740992');
    await t.pump();
    expect(editor(t).onSave, isNull);
    await t.enterText(streams, '9007199254740991');
    await t.pump();
    expect(editor(t).onSave, isNotNull);
    for (final entry in limits.entries) {
      final field = find.byKey(ValueKey(entry.key));
      expect(defaults[entry.key], entry.value);
      await t.enterText(field, '0');
      await t.pump();
      expect(editor(t).onSave, isNull);
      await t.enterText(field, '1');
      await t.pump();
      expect(editor(t).onSave, isNotNull);
    }
    editor(t).onSave!();
    await t.pumpAndSettle();
    final after = await session.api.adminResources();
    expect(after.catalog, before.catalog);
    expect(after.settings.where((s) => limits.containsKey(s.key)).map((s) => s.value), everyElement(1));
    expect(find.byKey(const ValueKey('limits:runtime')), findsOneWidget);
  });

  testWidgets('transfer timeout is separate from call quotas and accepts zero', (t) async {
    final session = await open(t);
    final settings = (await session.api.adminResources()).settings.skip(13);
    expect(settings.map((s) => s.key), [
      'readIdleSeconds',
      'writeIdleSeconds',
      'bridgeIdleSeconds',
      'transferSeconds',
    ]);
    final l = lookupAppLocalizations(const Locale('en'));
    for (final s in settings) {
      final field = find.byKey(ValueKey(s.key));
      expect(field, findsOneWidget);
      expect(
        t.widget<Section>(find.ancestor(of: field, matching: find.byType(Section))).title,
        l.resourcesExternal,
      );
      expect(s.unit, 's');
      expect(s.min, s.key == 'transferSeconds' ? 0 : 1);
      expect(s.max, 86400);
      expect(s.value, s.defaultValue);
      await t.enterText(field, '86401');
      await t.pump();
      expect(editor(t).onSave, isNull);
      await t.enterText(field, '86400');
      await t.pump();
      expect(editor(t).onSave, isNotNull);
    }
    expect(settings.last.defaultValue, 0);
    final transfer = find.byKey(const ValueKey('transferSeconds'));
    await t.enterText(transfer, '-1');
    await t.pump();
    expect(editor(t).onSave, isNull);
    await t.enterText(transfer, '0');
    await t.pump();
    editor(t).onSave!();
    await t.pumpAndSettle();
    final saved = (await session.api.adminResources()).settings;
    expect(saved.skip(13).map((s) => s.value), [86400, 86400, 86400, 0]);
    expect(saved.firstWhere((s) => s.key == 'wallSeconds').value, 600);
  });

  testWidgets('catalog filters by ID, value and explanation without changing the draft', (t) async {
    await open(t);
    final search = find.byKey(const ValueKey('limitsSearch'));
    final runtime = find.byKey(const ValueKey('limits:runtime'));
    final network = find.byKey(const ValueKey('limits:network'));
    await Scrollable.ensureVisible(t.element(runtime), alignment: 0.5);
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: runtime, matching: find.text('Runtime')));
    await t.pumpAndSettle();
    expect(t.widget<TRDisclosureRow>(runtime).open, isTrue);
    for (final query in [' NETWORK.VAULT ', 'https', 'security policy', 'isolated']) {
      await t.enterText(search, query);
      await t.pumpAndSettle();
      expect(t.widget<TRDisclosureRow>(network).open, isTrue);
      expect(find.textContaining('Keep workloads isolated'), findsOneWidget);
      expect(runtime, findsNothing);
    }
    await t.enterText(search, 'missing-limit');
    await t.pumpAndSettle();
    expect(find.text('No results'), findsOneWidget);
    await t.enterText(search, '');
    await t.pumpAndSettle();
    expect(t.widget<TRDisclosureRow>(runtime).open, isTrue);
    expect(t.widget<TRDisclosureRow>(network).open, isFalse);
    expect(editor(t).dirty, isFalse);
  });
  testWidgets('stale revision blocks replay and offers reload', (t) async {
    final session = await open(t);
    await t.enterText(heap, '768');
    await t.pump();
    (session.backend.resources['/api/admin/resources'] as Map)['revision'] = 2;
    editor(t).onSave!();
    await t.pumpAndSettle();
    expect(editor(t).dirty, isTrue);
    expect(editor(t).onSave, isNull);
    expect(find.textContaining('Settings changed on the server'), findsOneWidget);
    expect(find.text('Reload'), findsOneWidget);
  });
  for (final language in ['en', 'ko', 'ja']) {
    testWidgets('compact $language resource editor', (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      await open(t, language: language);
      expect(heap, findsOneWidget);
      final l = lookupAppLocalizations(Locale(language));
      final search = find.byKey(const ValueKey('limitsSearch'));
      expect(find.text('${l.resourcesFetchStreams} (${l.resourcesWorkerUnit})'), findsOneWidget);
      expect(find.textContaining(l.resourcesStreamsScope), findsOneWidget);
      expect(find.textContaining(l.resourcesTransferZero), findsOneWidget);
      for (final label in [
        l.resourcesFetch,
        l.resourcesReadIdle,
        l.resourcesWriteIdle,
        l.resourcesBridgeIdle,
        l.resourcesTransfer,
      ]) {
        expect(find.text('$label (${l.resourcesSeconds})'), findsOneWidget);
      }
      await t.ensureVisible(search);
      await t.enterText(search, l.resourcesReasonMemory);
      await t.pumpAndSettle();
      expect(find.textContaining(l.resourcesEngine), findsOneWidget);
      expect(find.text('QuickJS stack · 2 MiB'), findsOneWidget);
      await t.ensureVisible(find.text('RUNTIME_BUSY'));
      await t.pumpAndSettle();
    });
  }
}
