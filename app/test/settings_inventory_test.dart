import 'package:lucide_flutter/lucide_flutter.dart';

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/settings_framework.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/pages/browser_page.dart';
import 'package:unum_app/src/pages/subagents_page.dart';
import 'package:unum_app/src/pages/environments_page.dart';
import 'package:unum_app/src/router.dart';

// Public deep links must survive regrouping, including the gated developer page.
const _destinations = {
  SettingsCategory.model: 'model',
  SettingsCategory.instructions: 'instructions',
  SettingsCategory.skills: 'skills',
  SettingsCategory.subagents: 'subagents',
  SettingsCategory.notes: 'notes',
  SettingsCategory.scheduledTasks: 'scheduled-tasks',
  SettingsCategory.environments: 'environments',
  SettingsCategory.mcp: 'mcp',
  SettingsCategory.files: 'files',
  SettingsCategory.archive: 'archive',
  SettingsCategory.policy: 'policy',
  SettingsCategory.vault: 'vault',
  SettingsCategory.browser: 'browser',
  SettingsCategory.account: 'account',
  SettingsCategory.thisDevice: 'this-device',
  SettingsCategory.about: 'about',
  SettingsCategory.developer: 'developer',
};

class _Api implements CoreApi {
  int resets = 0;
  @override
  Future<void> resetBrowser() async {
    if (++resets == 1) throw const ApiException(503, 'Reset unavailable');
  }

  final revoked = <String>[];
  bool subagentsEnabled = true;
  bool failWrite = false;
  int writes = 0;
  Completer<void>? holdReads;
  final envEnabled = <String, bool>{};
  @override
  Future<EnvInfo> setEnvEnabled(String name, bool enabled) async {
    envEnabled[name] = enabled;
    return _env(name, enabled: enabled);
  }

  final requests = <String>[];
  final online = <OnlineDevice>[];
  @override
  Future<List<OnlineDevice>> devices() async => online;
  @override
  Future<void> requestDeviceUpdate(String connectionId) async {
    requests.add(connectionId);
  }

  @override
  Future<SubagentSettings> subagentSettings() async {
    final enabled = subagentsEnabled;
    await holdReads?.future;
    return SubagentSettings.fromJson({'enabled': enabled});
  }

  @override
  Future<SubagentSettings> updateSubagents({required bool enabled}) async {
    writes++;
    if (failWrite) throw const ApiException(503, 'Write failed');
    subagentsEnabled = enabled;
    return SubagentSettings.fromJson({'enabled': enabled});
  }

  @override
  Future<void> revokeSession(String id) async {
    revoked.add(id);
  }

  @override
  Future<List<SessionInfo>> sessions() async => [
    for (final current in [false, true])
      if (!revoked.contains('$current'))
        SessionInfo.fromJson({
          'name': current ? 'Browser' : 'Phone',
          'id': '$current',
          'created_at': 1,
          'last_seen': current ? DateTime.now().millisecondsSinceEpoch ~/ 1000 : 2,
          'current': current,
        }),
  ];
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends ChangeNotifier implements AppSession {
  @override
  final activity = ActivityStore();
  @override
  final _Api api = _Api();
  @override
  late final queries = SessionQueries(api);
  @override
  void dispose() {
    queries.dispose();
    super.dispose();
  }

  @override
  bool developer = false;
  @override
  Future<List<EnvInfo>> fetchEnvironments() async {
    final snapshot = [
      for (final name in ['studio', 'long-environment-name-for-project-builds'])
        _env(name, enabled: api.envEnabled[name] ?? true),
    ];
    await api.holdReads?.future;
    return snapshot;
  }

  @override
  ServerStatus? status;
  @override
  Future<void> signOut() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

EnvInfo _env(String name, {required bool enabled}) => EnvInfo.fromJson({
  'name': name,
  'state': 'connected',
  'provider': 'node',
  'enabled': enabled,
  'hostname': 'workstation.local',
  'description': 'Build · 개발 환경 · テスト',
});

/// A background refresh is in flight until [_Api.holdReads] completes.
Future<void> _changeRemotely(WidgetTester t, _Session session, String collection) async {
  session.api.holdReads = Completer<void>();
  session.activity.accept({
    'type': 'snapshot',
    'activities': [],
    'resources': {
      'instance_id': 'server',
      'projects': 0,
      'conversations': 0,
      'collections': {collection: _version++},
    },
  });
  await t.pump(const Duration(milliseconds: 200));
}

var _version = 1;

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('two triggers yield one confirmation and only one approval', (t) async {
    await t.pumpWidget(_app(const Text('owner')));
    final owner = t.element(find.text('owner'));
    Future<bool> request() => confirmSettingsDanger(owner, title: 'Remove item?', action: 'Remove');
    final first = request();
    final second = request();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog, skipOffstage: false), findsOneWidget);
    final approve = t.widget<TRButton>(find.widgetWithText(TRButton, 'Remove')).onPressed!;
    approve();
    approve();
    await t.pumpAndSettle();
    expect(find.text('owner'), findsOneWidget);
    expect(await Future.wait([first, second]), [true, false]);
    final next = request();
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(await next, isFalse);
  });

  testWidgets('refresh failure keeps delegation visible; retry never replays a write', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.activity.resources.reload = null;
    await t.pumpWidget(_app(SubagentsPage(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(SubagentsPage)).l10n;
    await _changeRemotely(t, session, 'settings');
    session.api.holdReads!.completeError(const ApiException(503, 'Read failed'));
    session.api.holdReads = null;
    await t.pump();
    await t.pump();
    expect(find.text('Read failed'), findsOneWidget);
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isTrue);
    session.api.subagentsEnabled = false;
    await t.tap(find.text(l.routerRetry));
    await t.pumpAndSettle();
    expect(find.byType(SettingsErrorState), findsNothing);
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
    expect(session.api.writes, 0);
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    session.api.failWrite = true;
    await t.tap(find.text(l.agentsEnable));
    await t.pumpAndSettle();
    expect(find.text('Write failed'), findsOneWidget);
    expect(find.text(l.routerRetry), findsNothing);
    expect(session.api.writes, 1);
    expect(session.api.subagentsEnabled, isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('browser reset requires fresh consent after cancellation or failure', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      _app(
        TRFeedbackRegion(
          semanticLabel: 'Status',
          child: BrowserSettings(session: session),
        ),
      ),
    );
    final l = t.element(find.byType(BrowserSettings)).l10n;
    for (final cancel in [true, false, false]) {
      await t.tap(find.text(l.browserResetAction));
      await t.pumpAndSettle();
      expect(find.text(l.browserResetWarning), findsOneWidget);
      await t.tap(find.text(cancel ? l.commonCancel : l.browserResetAction).last);
      await t.pumpAndSettle();
      if (cancel) expect(session.api.resets, 0);
      if (session.api.resets == 1) expect(find.text('Reset unavailable'), findsOneWidget);
    }
    expect(session.api.resets, 2);
    expect(find.text('Reset unavailable'), findsNothing);
    expect(find.text(l.browserResetDone), findsOneWidget);
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
  });

  test('capsules are absent from settings and settings search', () {
    final session = _Session();
    addTearDown(session.dispose);
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final query in [
        '',
        l.settingsCapsules,
        l.capsuleImport,
        l.capsuleExport,
        l.capsuleHistory,
        l.capsuleRestore,
        l.capsuleOpen,
        l.capsuleInternet,
        l.capsulePersonalData,
      ]) {
        expect(
          SettingsCategoryList(session: session, query: query).matches(SettingsCategory.capsules, l),
          isFalse,
        );
      }
    }
  });
  testWidgets('delegation can be disabled and re-enabled', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_app(SubagentsPage(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(SubagentsPage)).l10n;
    for (final enabled in [false, true]) {
      await t.tap(find.text(l.agentsEnable));
      await t.pumpAndSettle();
      expect(session.api.subagentsEnabled, enabled);
    }
  });

  testWidgets('delegation switch stays usable during a background refresh and keeps the change', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.activity.resources.reload = null;
    await t.pumpWidget(_app(SubagentsPage(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(SubagentsPage)).l10n;
    await _changeRemotely(t, session, 'settings');
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).disabled, isFalse);
    await t.tap(find.text(l.agentsEnable));
    await t.pump();
    expect(session.api.subagentsEnabled, isFalse);
    // The stale read started before the change and must not restore it.
    session.api.holdReads!.complete();
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
  });

  testWidgets('environment switch stays usable during a background refresh and keeps the change', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.activity.resources.reload = null;
    await t.pumpWidget(_app(EnvironmentsPage(session: session, onUnauthorized: () => fail('unauthorized'))));
    await t.pumpAndSettle();
    await _changeRemotely(t, session, 'envs');
    final studio = find.byType(TRSwitch).first;
    expect(t.widget<TRSwitch>(studio).disabled, isFalse);
    await t.tap(studio);
    await t.pump();
    expect(session.api.envEnabled, {'studio': false});
    session.api.holdReads!.complete();
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(studio).checked, isFalse);
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(studio).checked, isFalse);
    expect(t.widget<TRSwitch>(find.byType(TRSwitch).last).checked, isTrue);
  });

  for (final locale in ['ko', 'ja', 'en']) {
    testWidgets('subagent preferences show only the delegation switch ($locale)', (t) async {
      final session = _Session();
      addTearDown(session.dispose);
      addTearDown(() => t.binding.setSurfaceSize(null));
      for (final width in [320.0, 390.0, 430.0, 768.0, 1280.0]) {
        await t.binding.setSurfaceSize(Size(width, 3000));
        for (final scale in [1.0, 1.3, 2.0]) {
          await t.pumpWidget(
            MaterialApp(
              locale: Locale(locale),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: TinyrackTheme.light(),
              home: Scaffold(
                body: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                    child: TRUiDensityScope(
                      density: width < 600 ? TRUiDensity.comfortable : TRUiDensity.standard,
                      child: SubagentsPage(session: session),
                    ),
                  ),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
          expect(t.takeException(), isNull);
          final l = t.element(find.byType(SubagentsPage)).l10n;
          expect(find.text(l.agentsEnable), findsOneWidget);
          expect(find.text(l.agentsDelegationHint), findsOneWidget);
          expect(find.byType(TRNavigationRow), findsOneWidget);
          expect(find.byType(TRSelect<int>), findsNothing);
        }
      }
    });
    testWidgets('environment names wrap without displacing actions ($locale)', (tester) async {
      final session = _Session();
      addTearDown(session.dispose);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final width in [320.0, 390.0, 430.0, 768.0, 1280.0]) {
        await tester.binding.setSurfaceSize(Size(width, 3000));
        for (final scale in [1.0, 1.3, 2.0]) {
          await tester.pumpWidget(
            MaterialApp(
              locale: Locale(locale),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: TinyrackTheme.light(),
              home: Scaffold(
                body: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                    child: TRUiDensityScope(
                      density: width < 600 ? TRUiDensity.comfortable : TRUiDensity.standard,
                      child: EnvironmentsPage(session: session, onUnauthorized: () => fail('unauthorized')),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$width at $scale');
          expect(find.byType(TRSettingsGroup), findsOneWidget);
          final rows = find.byType(TRNavigationRow);
          expect(rows, findsNWidgets(2));
          final labels = tester
              .widgetList<TRNavigationRow>(rows)
              .map((row) => tester.getRect(find.byWidget(row.label)))
              .toList();
          final controls = find.byType(TRSwitch);
          expect(controls, findsNWidgets(2));
          expect(labels.first.left, closeTo(labels.last.left, 1));
          expect(tester.getCenter(controls.first).dx, closeTo(tester.getCenter(controls.last).dx, 1));
          for (final (i, label) in labels.indexed) {
            expect(label.right, lessThanOrEqualTo(tester.getRect(controls.at(i)).left));
            final menu = find.descendant(of: rows.at(i), matching: find.byType(TRMenu));
            expect(
              tester.getRect(menu).left - tester.getRect(controls.at(i)).right,
              greaterThanOrEqualTo(TRSpacing.small),
            );
            expect(tester.getSize(rows.at(i)).height, greaterThanOrEqualTo(64));
          }
        }
      }
    });
  }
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
        expect(find.byType(TRSettingsGroup), findsNWidgets(compact ? 5 : 0));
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
      await tester.pumpAndSettle();
      expect(find.byType(TRListCard), findsNothing);
      expect(find.byType(TRSettingsGroup), findsNWidgets(2));
      expect(find.text('Change password'), mode == 'oidc' ? findsNothing : findsOneWidget);
      expect(find.text('Signed-in devices'), findsOneWidget);
      expect(find.text('Sign out'), findsOneWidget);
      expect(find.text('Revoke'), findsOneWidget);
      expect(
        tester.getTopLeft(find.textContaining('Browser ·')).dy,
        lessThan(tester.getTopLeft(find.text('Phone')).dy),
      );
    }
  });

  testWidgets('only the explicitly associated environment can update the desktop host', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.api.online.add(
      OnlineDevice.fromJson({
        'id': 'link',
        'session': 'test',
        'name': 'Work PC',
        'update_state': 'idle',
        'update_host': 'studio',
      }),
    );
    await t.pumpWidget(_app(EnvironmentsPage(session: session, onUnauthorized: () => fail('unauthorized'))));
    await t.pumpAndSettle();
    await t.tap(find.byType(TRMenu).last);
    await t.pumpAndSettle();
    expect(find.text('Update'), findsNothing);
    await t.tapAt(const Offset(1, 1));
    await t.pumpAndSettle();
    await t.tap(find.byType(TRMenu).first);
    await t.pumpAndSettle();
    await t.tap(find.text('Update'));
    await t.pumpAndSettle();
    expect(find.text('Update Unum on Work PC?'), findsOneWidget);
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Update')));
    await t.pumpAndSettle();
    expect(session.api.requests, ['link']);
  });

  testWidgets('update confirms the target, queues by connection and refreshes reported status', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    OnlineDevice device(String? state) => OnlineDevice.fromJson({
      'id': 'link',
      'session': 'false',
      'name': 'Phone',
      'app_version': '1.2.3',
      'update_state': state,
    });
    session.api.online.add(device('available'));
    await t.pumpWidget(_app(AccountSettings(session: session)));
    await t.pumpAndSettle();
    expect(find.textContaining('Unum 1.2.3 · Update available'), findsOneWidget);
    for (final action in ['Cancel', 'Update']) {
      await t.tap(find.byType(TRMenu));
      await t.pumpAndSettle();
      expect(find.text('Revoke'), findsOneWidget);
      await t.tap(find.text('Update'));
      await t.pumpAndSettle();
      expect(find.text('Update Unum on Phone?'), findsOneWidget);
      expect(find.textContaining('latest stable release'), findsOneWidget);
      expect(session.api.requests, isEmpty);
      await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(action)));
      await t.pumpAndSettle();
    }
    expect(session.api.requests, ['link']);
    expect(find.textContaining('Update available'), findsOneWidget);
    for (final state in ['installing', null]) {
      session.api.online[0] = device(state);
      expect(find.byIcon(LucideIcons.refreshCw), findsNothing);
      session.activity.accept({
        'type': 'snapshot',
        'activities': [],
        'resources': {
          'instance_id': 'server',
          'projects': 0,
          'conversations': 0,
          'collections': {'sessions': state == null ? 2 : 1},
        },
      });
      await t.pump(const Duration(milliseconds: 200));
      await t.pumpAndSettle();
      expect(find.textContaining('Installing…'), state == null ? findsNothing : findsOneWidget);
    }
    expect(find.byType(TRMenu), findsNothing);
    expect(find.text('Revoke'), findsOneWidget);
    expect(session.api.requests, ['link']);
  });

  testWidgets('revocation requires consent for the named session and refreshes the list', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_app(AccountSettings(session: session)));
    await t.pumpAndSettle();
    for (final action in ['Cancel', 'Revoke']) {
      await t.tap(find.text('Revoke'));
      await t.pumpAndSettle();
      expect(find.text('Sign out Phone?'), findsOneWidget);
      expect(session.api.revoked, isEmpty);
      await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(action)));
      await t.pumpAndSettle();
    }
    expect(session.api.revoked, ['false']);
    expect(find.text('Phone'), findsNothing);
    expect(find.textContaining('Browser ·'), findsOneWidget);
    expect(find.text('Revoke'), findsNothing);
  });

  testWidgets('phone account action pitch stays compact without shrinking touch targets', (tester) async {
    final session = _Session();
    addTearDown(session.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      _app(
        TRUiDensityScope(
          density: TRUiDensity.comfortable,
          child: AccountSettings(session: session),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final rows = find.byType(TRNavigationRow);
    final first = tester.getRect(rows.first);
    final second = tester.getRect(rows.at(1));
    expect(first.height, 52);
    final device = tester.getRect(rows.at(2));
    final name = tester.getRect(find.textContaining('Browser ·'));
    final activity = tester.getRect(find.textContaining('Active ').first);
    // Short rows stay at their minimum; wrapping preserves a small inset.
    final contentHeight = activity.bottom - name.top;
    expect(device.height, closeTo((contentHeight + 2 * TRSpacing.small).clamp(64, double.infinity), 1));
    expect(name.top - device.top, closeTo(device.bottom - activity.bottom, 1));
    // Older activity labels must wrap rather than collapse the tap target.
    expect(tester.getSize(rows.at(3)).height, greaterThanOrEqualTo(64));
    expect(second.height, closeTo(first.height, 1));
    expect(second.top - first.bottom, 1);
    expect(first.left, second.left);
    expect(first.right, second.right);
  });

  test('every settings destination has a unique, stable deep link', () {
    expect(_destinations.keys, unorderedEquals(SettingsCategory.destinations));
    expect(_destinations.values.toSet(), hasLength(_destinations.length));
    for (final entry in _destinations.entries) {
      expect(Routes.settingsCategory(entry.key), '/settings/${entry.value}');
      expect(SettingsCategory.parse(entry.value), entry.key);
    }
  });
}
