import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';

// Public deep links must survive regrouping, including the gated developer page.
const _destinations = {
  SettingsCategory.model: 'model',
  SettingsCategory.instructions: 'instructions',
  SettingsCategory.skills: 'skills',
  SettingsCategory.subagents: 'subagents',
  SettingsCategory.notes: 'notes',
  SettingsCategory.scheduledTasks: 'scheduled-tasks',
  SettingsCategory.capsules: 'capsules',
  SettingsCategory.environments: 'environments',
  SettingsCategory.mcp: 'mcp',
  SettingsCategory.files: 'files',
  SettingsCategory.policy: 'policy',
  SettingsCategory.vault: 'vault',
  SettingsCategory.devices: 'devices',
  SettingsCategory.account: 'account',
  SettingsCategory.thisDevice: 'this-device',
  SettingsCategory.about: 'about',
  SettingsCategory.developer: 'developer',
};

class _Session extends ChangeNotifier implements AppSession {
  @override
  bool developer = false;
  @override
  ServerStatus? status;
  @override
  Future<void> signOut() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: child),
);

void main() {
  for (final compact in [true, false]) {
    testWidgets('five settings groups expose each permitted destination once (compact: $compact)', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 2000);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final session = _Session();
      addTearDown(session.dispose);
      await tester.pumpWidget(_app(SettingsCategoryList(session: session, compact: compact)));
      final l = tester.element(find.byType(SettingsCategoryList)).l10n;
      for (final developer in [false, true]) {
        session.developer = developer;
        await tester.pumpWidget(_app(SettingsCategoryList(session: session, compact: compact)));
        expect(find.byType(TRNavigationSection), findsNWidgets(5));
        final rows = tester.widgetList<TRNavigationRow>(find.byType(TRNavigationRow));
        expect(rows.map((row) => (row.label as Text).data), [
          for (final category in _destinations.keys)
            if (category != SettingsCategory.developer || developer) category.label(l),
        ]);
        final labels = rows.map((row) => tester.getRect(find.byWidget(row.label))).toList();
        final heights = rows.map((row) => tester.getSize(find.byWidget(row)).height).toList();
        for (final bounds in labels) {
          expect(bounds.left, closeTo(labels.first.left, 1));
        }
        for (final height in heights) {
          expect(height, closeTo(heights.first, 1));
        }
        for (final row in rows) {
          expect(row.description, isNull);
          expect(row.disclosure, compact);
        }
      }
    });
  }

  testWidgets('account keeps device access and sign-out available for OIDC-only servers', (tester) async {
    final session = _Session();
    addTearDown(session.dispose);
    for (final mode in ['password', 'oidc']) {
      session.status = ServerStatus.fromJson({
        'name': 'Unum',
        'version': 'test',
        'configured': true,
        'auth': {'mode': mode},
        'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
      });
      await tester.pumpWidget(_app(AccountSettings(session: session)));
      expect(find.byType(TRListCard), findsNWidgets(2));
      expect(find.text('Change password'), mode == 'oidc' ? findsNothing : findsOneWidget);
      expect(find.text('Signed-in devices'), findsOneWidget);
      expect(find.text('Sign out'), findsOneWidget);
      final rows = find.byType(TRNavigationRow);
      final reference = tester.getRect(rows.first);
      for (final row in tester.widgetList<TRNavigationRow>(rows)) {
        final bounds = tester.getRect(find.byWidget(row));
        expect(bounds.left, closeTo(reference.left, 1));
        expect(bounds.right, closeTo(reference.right, 1));
        expect(bounds.height, closeTo(reference.height, 1));
        expect(tester.getCenter(find.byWidget(row.leading!)).dy, closeTo(bounds.center.dy, 1));
      }
    }
  });

  test('every settings destination has a unique, stable deep link', () {
    expect(_destinations.keys, unorderedEquals(SettingsCategory.values));
    expect(_destinations.values.toSet(), hasLength(_destinations.length));
    for (final entry in _destinations.entries) {
      expect(Routes.settingsCategory(entry.key), '/settings/${entry.value}');
      expect(SettingsCategory.parse(entry.value), entry.key);
    }
  });
}
