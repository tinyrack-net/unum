import 'package:lucide_flutter/lucide_flutter.dart';

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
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
import 'package:unum_app/src/pages/environments_page.dart';
import 'package:unum_app/src/router.dart';

import 'capture_fonts.dart';

// Public deep links must survive regrouping, including the gated developer page.
const _destinations = {
  SettingsCategory.general: 'general',
  SettingsCategory.users: 'users',
  SettingsCategory.resources: 'resources',
  SettingsCategory.model: 'model',
  SettingsCategory.instructions: 'instructions',
  SettingsCategory.agents: 'agents',
  SettingsCategory.chat: 'chat',
  SettingsCategory.skills: 'skills',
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
  SettingsCategory.connect: 'connect',
  SettingsCategory.thisDevice: 'this-device',
  SettingsCategory.about: 'about',
  SettingsCategory.developer: 'developer',
};

class _Api implements CoreApi {
  final openedProfiles = <String>[];
  @override
  Never? directBrowserSocket(String profile) {
    openedProfiles.add(profile);
    return null;
  }

  final profiles = ['default'];
  @override
  Future<List<BrowserProfile>> browserProfiles() async => [for (final p in profiles) BrowserProfile(p, p)];

  @override
  Future<BrowserProfile> addBrowserProfile(String name, {String description = ''}) async {
    profiles.add(name);
    return BrowserProfile(name, name, const [], description);
  }

  @override
  Future<void> deleteBrowserProfile(String profile) async {
    profiles.remove(profile);
  }

  int resets = 0;
  @override
  Future<void> resetBrowserProfile(String profile, {required bool unlink}) async {
    expect(profile, 'default');
    expect(unlink, isTrue);
    if (++resets == 1) throw const ApiException(503, 'Reset unavailable');
  }

  final revoked = <String>[];
  Completer<void>? holdReads;
  final created = <String>[];
  @override
  Future<CreatedEnv> createEnv({required String name, WslOrigin? wsl}) async {
    created.add(name);
    return CreatedEnv(environment(name), 'demo');
  }

  final writes = <String>[];
  bool failAccess = false;
  final envEnabled = <String, bool>{};
  final envDetails = <String, (String, String)>{};
  final disconnected = <String>[];

  EnvInfo environment(String name) => EnvInfo.fromJson({
    'name': name,
    'state': 'connected',
    'enabled': envEnabled[name] ?? true,
    'hostname': 'workstation.local',
    'display_name': envDetails[name]?.$1 ?? name,
    'description': envDetails[name]?.$2 ?? _description,
  });

  @override
  Future<EnvInfo> setEnvEnabled(String name, bool enabled) async {
    writes.add('access');
    if (failAccess) throw const ApiException(503, 'Access failed');
    envEnabled[name] = enabled;
    return environment(name);
  }

  @override
  Future<EnvInfo> setEnvDetails(String name, String displayName, String description) async {
    writes.add('details');
    envDetails[name] = (displayName, description);
    return environment(name);
  }

  @override
  Future<void> deleteEnv(String name) async => disconnected.add(name);

  final requests = <String>[];
  final online = <OnlineDevice>[];
  @override
  Future<List<OnlineDevice>> devices() async => online;
  @override
  Future<void> requestDeviceUpdate(String connectionId) async {
    requests.add(connectionId);
  }

  @override
  Future<void> revokeSession(String id) async {
    revoked.add(id);
  }

  @override
  Future<AccountInfo> me() async => AccountInfo.fromJson({
    'id': 'me',
    'has_password': true,
    'has_oidc': false,
    'email': 'me@example.test',
    'display_name': 'Me',
    'role': 'user',
    'status': 'active',
  });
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
  bool mobileNotifications = false;
  @override
  bool get isConnect => false;
  @override
  bool get isDemo => false;

  @override
  CoreConfig get config => const CoreConfig(baseUrl: 'https://example.test');
  @override
  final settingsExits = SettingsExits();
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
      for (final name in ['studio', _longName, ...api.created])
        if (!api.disconnected.contains(name)) api.environment(name),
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

const _longName = 'long-environment-name-for-project-builds';
const _description = 'Build · 개발 환경 · テスト';

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

Widget _environmentApp(_Session session) {
  final path = Routes.settingsCategory(SettingsCategory.environments);
  final router = GoRouter(
    initialLocation: path,
    routes: [
      GoRoute(
        path: path,
        builder: (_, _) => Scaffold(
          body: EnvironmentsPage(session: session, onUnauthorized: () => fail('unauthorized')),
        ),
        routes: [
          GoRoute(
            path: ':id',
            onExit: (_, _) => session.settingsExits.check(SettingsDraft.environment),
            builder: (_, state) => Scaffold(
              body: EnvironmentSettingsPage(
                session: session,
                id: state.pathParameters['id']!,
                leading: const SettingsUp(),
              ),
            ),
          ),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  return MaterialApp.router(
    localizationsDelegates: appDelegates,
    theme: TinyrackTheme.light(),
    routerConfig: router,
  );
}

Future<void> _openEnvironment(WidgetTester t, String name) async {
  await _tap(t, find.widgetWithText(TRNavigationRow, name));
  expect(find.byType(TRSwitch), findsOneWidget);
  expect(find.byType(EditableText), findsNWidgets(2));
}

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
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  testWidgets('two triggers yield one confirmation and only one approval', (t) async {
    await t.pumpWidget(_app(const Text('owner')));
    final owner = t.element(find.text('owner'));
    Future<bool> request() => confirmSettingsDanger(owner, title: 'Remove item?', action: 'Remove');
    final first = request();
    final second = request();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog, skipOffstage: false), findsOneWidget);
    final cancel = find.widgetWithText(TRButton, 'Cancel');
    final commit = find.widgetWithText(TRButton, 'Remove');
    expect(t.widget<TRButton>(cancel).appearance, TRAppearance.ghost);
    expect(t.getRect(cancel).height, t.getRect(commit).height);
    expect(t.getCenter(cancel).dy, t.getCenter(commit).dy);
    final approve = t.widget<TRButton>(commit).onPressed!;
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

  testWidgets('one mobile tap opens only the requested profile, not its settings', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 800);
    addTearDown(t.view.reset);
    final session = _Session();
    session.api.profiles.add('Personal');
    addTearDown(session.dispose);
    await t.pumpWidget(_app(BrowserSettings(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    final action = find.byWidgetPredicate(
      (w) => w is TRIconButton && w.label == '${l.directBrowserOpen} · Personal',
    );
    await t.tap(action);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(session.api.openedProfiles, ['Personal']);
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
  });

  testWidgets('browser creates a named profile and deletes only after confirmation', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final router = GoRouter(
      initialLocation: '/settings/browser',
      routes: [
        GoRoute(
          path: '/settings/browser',
          builder: (_, _) => BrowserSettings(session: session),
          routes: [
            GoRoute(
              path: 'new',
              onExit: (_, _) => session.settingsExits.check(SettingsDraft.browserProfile),
              builder: (_, _) => BrowserSettings(session: session, creating: true),
            ),
            GoRoute(
              path: 'profiles/:name',
              builder: (_, state) => BrowserSettings(session: session, profile: state.pathParameters['name']),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        routerConfig: router,
        builder: (_, child) => Scaffold(body: child),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    final open = find.byWidgetPredicate(
      (w) => w is TRIconButton && w.label == '${l.directBrowserOpen} · default',
    );
    expect(find.text(l.browserChooseProfile), findsNothing);
    expect(t.widget<TRIconButton>(open).onPressed, isNotNull);
    expect(open.hitTestable(), findsOneWidget);
    expect(t.getRect(open).overlaps(t.getRect(find.text('default'))), isFalse);
    expect(find.text('default'), findsOneWidget);
    expect(find.text(l.browserDeleteAction), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    await t.tap(find.byIcon(LucideIcons.plus));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).first, 'Studio');
    await t.pumpAndSettle();
    await t.ensureVisible(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.browserAddProfile));
    await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.browserAddProfile));
    await t.pumpAndSettle();
    expect(find.text('Studio'), findsNWidgets(2));
    await t.ensureVisible(find.text(l.browserDeleteAction));
    await t.tap(find.text(l.browserDeleteAction));
    await t.pumpAndSettle();
    expect(find.text(l.browserDeleteWarning), findsOneWidget);
    expect(session.api.profiles, ['default', 'Studio']);
    await t.tap(find.text(l.commonDelete).last);
    await t.pumpAndSettle();
    expect(session.api.profiles, ['default']);
    expect(router.state.uri.path, '/settings/browser');
  });

  testWidgets('browser reset requires fresh consent after cancellation or failure', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      _app(
        TRFeedbackRegion(
          semanticLabel: 'Status',
          child: BrowserSettings(session: session, profile: 'default'),
        ),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    for (final cancel in [true, false, false]) {
      await t.ensureVisible(find.text(l.browserResetAction));
      await t.pumpAndSettle();
      await t.tap(find.text(l.browserResetAction));
      await t.pumpAndSettle();
      expect(find.text(l.browserResetTitle('default')), findsOneWidget);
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

  test('subagent searches lead to Agents in every locale', () {
    final session = _Session();
    addTearDown(session.dispose);
    expect(SettingsCategory.destinations.map((c) => c.slug), isNot(contains('subagents')));
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final query in [l.subagentTitle, l.profileDelegate]) {
        expect(
          SettingsCategoryList(session: session, query: query).matches(SettingsCategory.agents, l),
          isTrue,
        );
      }
    }
  });

  test('prompt searches lead to developer options only while they are on', () {
    final session = _Session();
    addTearDown(session.dispose);
    expect(SettingsCategory.destinations.map((c) => c.slug), isNot(contains('prompts')));
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final query in [
        l.settingsPrompts,
        l.promptSystem,
        l.promptReferenceGroup('compaction'),
        'system prompt',
        'compaction',
      ]) {
        for (final on in [true, false]) {
          session.developer = on;
          final list = SettingsCategoryList(session: session, query: query);
          expect(
            SettingsCategory.values.where((c) => list.matches(c, l)),
            on ? [SettingsCategory.developer] : isEmpty,
            reason: '$locale $query',
          );
        }
      }
    }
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
      ]) {
        expect(
          SettingsCategoryList(session: session, query: query).matches(SettingsCategory.capsules, l),
          isFalse,
        );
      }
    }
  });
  testWidgets('creation validates, pairs once, then opens a real environment named new', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    final l = t.element(find.byType(EnvironmentsPage)).l10n;
    final add = find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.environmentsAdd);
    await _tap(t, add);
    String id() => t.widget<EnvironmentSettingsPage>(find.byType(EnvironmentSettingsPage)).id;
    expect(id(), 'new');
    for (final value in ['Invalid', 'studio', 'new']) {
      await t.enterText(find.byType(EditableText), value);
      await t.pumpAndSettle();
      expect(session.api.created, isEmpty);
      if (value == 'new') {
        await _tap(t, add);
      } else {
        expect(t.widget<TRIconButton>(add).onPressed, isNull);
        expect(t.widget<TRTextField>(find.byType(TRTextField)).errorText, isNotNull);
      }
    }
    expect(session.api.created, ['new']);
    expect(find.text(l.environmentsConnectYourComputer), findsOneWidget);
    await _tap(t, find.text(l.chatDone));
    await _openEnvironment(t, 'new');
    expect(id(), 'env-new');
    expect(find.text(l.environmentsConnectYourComputer), findsNothing);
    await t.enterText(find.byType(EditableText).first, 'edited');
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsOneWidget);
    expect(session.api.envDetails, isEmpty);
  });

  testWidgets('environment switch stays usable during a background refresh and keeps the change', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.activity.resources.reload = null;
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    await _openEnvironment(t, 'studio');
    await _changeRemotely(t, session, 'envs');
    final toggle = find.byWidgetPredicate((w) => w is TRNavigationRow && w.checked != null);
    expect(t.widget<TRNavigationRow>(toggle).checked, isTrue);
    await t.tap(toggle);
    await t.pump();
    expect(session.api.envEnabled, isEmpty);
    expect(session.api.envDetails, isEmpty);
    session.api.holdReads!.complete();
    await t.pumpAndSettle();
    expect(t.widget<TRNavigationRow>(toggle).checked, isFalse);
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(t.widget<TRNavigationRow>(toggle).checked, isFalse);
    final l = t.element(find.byType(EnvironmentSettingsPage)).l10n;
    await _tap(t, find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave));
    expect(session.api.envEnabled, {'studio': false});
    expect(session.api.writes, ['access']);
  });

  Editing editor(WidgetTester t) => t.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing;

  testWidgets('environment toggle reverts cleanly and discards without writes', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    await _openEnvironment(t, 'studio');
    final l = t.element(find.byType(EnvironmentSettingsPage)).l10n;
    for (final changed in [true, false, true]) {
      await _tap(t, find.byWidgetPredicate((w) => w is TRNavigationRow && w.checked != null));
      expect(editor(t).onSave != null, changed);
      expect(
        t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, l.environmentDisconnect)).onPressed ==
            null,
        changed,
      );
    }
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text(l.commonDiscard));
    await _openEnvironment(t, 'studio');
    expect(editor(t).dirty, isFalse);
    expect(session.api.writes, isEmpty);
  });

  testWidgets('environment validates and retries only failed access after details save', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final api = session.api..failAccess = true;
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    await _openEnvironment(t, 'studio');
    await _tap(t, find.byWidgetPredicate((w) => w is TRNavigationRow && w.checked != null));
    final fields = find.byType(EditableText);
    await t.enterText(fields.first, '   ');
    await t.pumpAndSettle();
    expect(editor(t).save, isNull);
    expect(t.widget<TRTextField>(find.byType(TRTextField)).errorText, isNotNull);
    await t.enterText(fields.first, ' Studio PC ');
    await t.enterText(fields.last, 'x' * 1001);
    await t.pumpAndSettle();
    expect(editor(t).save, isNull);
    expect(t.widget<TRTextarea>(find.byType(TRTextarea)).errorText, isNotNull);
    await t.enterText(fields.last, ' Builds ');
    await t.pumpAndSettle();
    expect(api.writes, isEmpty);
    final save = editor(t).save!;
    save();
    save();
    await t.pumpAndSettle();
    expect(api.writes, ['details', 'access']);
    expect(api.envDetails['studio'], ('Studio PC', 'Builds'));
    expect(find.text('Access failed'), findsOneWidget);
    api.failAccess = false;
    editor(t).save!();
    await t.pumpAndSettle();
    expect(api.writes, ['details', 'access', 'access']);
    expect(api.envEnabled['studio'], isFalse);
  });

  testWidgets('environment live refresh merges untouched fields and blocks competing edits', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.activity.resources.reload = null;
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    await _openEnvironment(t, 'studio');
    final fields = find.byType(EditableText);
    await t.enterText(fields.first, 'Local');
    for (final name in ['studio', 'Remote']) {
      session.api.envDetails['studio'] = (name, 'Updated');
      await _changeRemotely(t, session, 'envs');
      session.api.holdReads!.complete();
      await t.pumpAndSettle();
      expect(t.widget<EditableText>(fields.first).controller.text, 'Local');
      expect(t.widget<EditableText>(fields.last).controller.text, 'Updated');
      expect(editor(t).save == null, name == 'Remote');
    }
    expect(find.byType(SettingsErrorState), findsOneWidget);
    expect(session.api.writes, isEmpty);
  });

  testWidgets('environment details save both fields for the tapped row only on Save', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    final l = t.element(find.byType(EnvironmentsPage)).l10n;
    await _openEnvironment(t, _longName);
    for (final label in [l.environmentId, l.environmentHostname]) {
      final row = t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, label));
      expect(row.description, isNull);
      expect(row.onPressed, isNull);
      expect(row.trailing, isNull);
      expect(row.label, isA<Row>());
    }
    final fields = find.byType(EditableText);
    expect(t.widget<EditableText>(fields.first).controller.text, _longName);
    expect(t.widget<EditableText>(fields.last).controller.text, _description);
    await t.enterText(fields.first, 'Build machine');
    await t.enterText(fields.last, 'Desktop builds');
    await t.pumpAndSettle();
    expect(session.api.envDetails, isEmpty);
    await _tap(t, find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave));
    expect(session.api.envDetails, {_longName: ('Build machine', 'Desktop builds')});
    expect(session.api.envEnabled, isEmpty);
    expect(find.widgetWithText(TRNavigationRow, 'studio'), findsOneWidget);
    await _openEnvironment(t, 'Build machine');
    expect(t.widget<EditableText>(fields.last).controller.text, 'Desktop builds');
  });

  testWidgets('disconnect requires confirmation and removes only the selected environment', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    final l = t.element(find.byType(EnvironmentsPage)).l10n;
    await _openEnvironment(t, 'studio');
    for (final approve in [false, true]) {
      await _tap(t, find.text(l.environmentDisconnect));
      final dialog = find.byType(TRAlertDialog);
      final title = find.text(l.environmentDisconnectTitle('studio'));
      expect(find.descendant(of: dialog, matching: title), findsOneWidget);
      expect(session.api.disconnected, isEmpty);
      final action = approve ? l.environmentDisconnect : l.commonCancel;
      await _tap(t, find.descendant(of: dialog, matching: find.text(action)));
      if (!approve) expect(session.api.disconnected, isEmpty);
    }
    expect(session.api.disconnected, ['studio']);
    expect(find.widgetWithText(TRNavigationRow, 'studio'), findsNothing);
    expect(find.widgetWithText(TRNavigationRow, _longName), findsOneWidget);
  });

  for (final locale in ['ko', 'ja', 'en']) {
    testWidgets('environment rows stay single-line with no inline controls ($locale)', (tester) async {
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
          expect(find.descendant(of: rows, matching: find.byType(TRSwitch)), findsNothing);
          expect(find.descendant(of: rows, matching: find.byType(TRMenu)), findsNothing);
          expect(find.textContaining(_description), findsNothing);
          expect(find.textContaining('workstation.local'), findsNothing);
          final short = find.text('studio');
          final long = find.text(_longName);
          expect(tester.getRect(short).left, closeTo(tester.getRect(long).left, 1));
          expect(tester.getSize(long).height, closeTo(tester.getSize(short).height, 1));
          expect(tester.getSize(rows.last).height, closeTo(tester.getSize(rows.first).height, 1));
          for (final row in tester.widgetList<TRNavigationRow>(rows)) {
            expect(row.description, isNull);
          }
        }
      }
    });
  }
  for (final compact in [true, false]) {
    testWidgets('six settings groups expose each permitted destination once (compact: $compact)', (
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
        expect(find.byType(TRSettingsSection), findsNWidgets(6));
        expect(
          tester.widgetList<TRSettingsSection>(find.byType(TRSettingsSection)).last.title,
          l.settingsApp,
        );
        expect(
          find.descendant(of: find.byType(TRNavigationPane), matching: find.text(l.settingsAbout)),
          findsOneWidget,
        );
        expect(find.byType(TRSettingsGroup), findsNWidgets(6));
        final rows = tester.widgetList<TRNavigationRow>(find.byType(TRNavigationRow));
        expect(rows.map((row) => (row.label as Text).data), [
          for (final category in SettingsCategory.destinations.where(
            (c) =>
                c.parent == null &&
                c != SettingsCategory.users &&
                c != SettingsCategory.connect &&
                c != SettingsCategory.resources,
          ))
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
          expect(row.selected, isFalse);
        }
      }
      await tester.pumpWidget(
        _app(SettingsCategoryList(session: session, compact: compact, selected: SettingsCategory.vault)),
      );
      final selected = tester
          .widgetList<TRNavigationRow>(find.byType(TRNavigationRow))
          .where((row) => row.selected);
      expect((selected.single.label as Text).data, SettingsCategory.vault.label(l));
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
        'protocol_version': appProtocolVersion,
        'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
      });
      await tester.pumpWidget(_app(AccountSettings(session: session)));
      await tester.pumpAndSettle();
      expect(find.byType(TRListCard), findsNothing);
      expect(find.byType(TRSettingsGroup), findsNWidgets(2));
      expect(find.text('Change password'), mode == 'oidc' ? findsNothing : findsOneWidget);
      expect(find.text('Signed-in devices'), findsOneWidget);
      expect(find.text('Sign out'), findsNWidgets(2));
      expect(_phoneSignOut(), findsOneWidget);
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
    await t.pumpWidget(_environmentApp(session));
    await t.pumpAndSettle();
    await _openEnvironment(t, _longName);
    expect(find.text('Update'), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _openEnvironment(t, 'studio');
    await _tap(t, find.text('Update'));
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
      expect(find.text('Sign out'), findsNWidgets(2));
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
    expect(_phoneSignOut(), findsOneWidget);
    expect(session.api.requests, ['link']);
  });

  testWidgets('revocation requires consent for the named session and refreshes the list', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_app(AccountSettings(session: session)));
    await t.pumpAndSettle();
    for (final action in ['Cancel', 'Sign out']) {
      await t.tap(_phoneSignOut());
      await t.pumpAndSettle();
      expect(find.text('Sign out Phone?'), findsOneWidget);
      expect(session.api.revoked, isEmpty);
      await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(action)));
      await t.pumpAndSettle();
    }
    expect(session.api.revoked, ['false']);
    expect(find.text('Phone'), findsNothing);
    expect(find.textContaining('Browser ·'), findsOneWidget);
    expect(_phoneSignOut(), findsNothing);
  });

  testWidgets('phone account action pitch stays compact without shrinking touch targets', (tester) async {
    final session = _Session()
      ..status = ServerStatus.fromJson({
        'name': 'Unum',
        'version': 'test',
        'configured': true,
        'auth': {'mode': 'password'},
        'protocol_version': appProtocolVersion,
        'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
      });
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
    Rect row(Finder label) =>
        tester.getRect(find.ancestor(of: label, matching: find.byType(TRNavigationRow)));
    final first = row(find.text('Change password'));
    final second = row(find.text('Sign out').first);
    expect(first.height, 48);
    final device = row(find.textContaining('Browser ·'));
    final name = tester.getRect(find.textContaining('Browser ·'));
    final activity = tester.getRect(find.textContaining('Active ').first);
    // Short rows stay at their minimum; wrapping preserves a small inset.
    final contentHeight = activity.bottom - name.top;
    expect(device.height, closeTo((contentHeight + 2 * TRSpacing.small).clamp(56, double.infinity), 1));
    expect(name.top - device.top, closeTo(device.bottom - activity.bottom, 1));
    // Older activity labels must wrap rather than collapse the tap target.
    expect(row(find.text('Phone')).height, greaterThanOrEqualTo(56));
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

Finder _phoneSignOut() =>
    find.descendant(of: find.byKey(const ValueKey('session-false')), matching: find.text('Sign out'));
