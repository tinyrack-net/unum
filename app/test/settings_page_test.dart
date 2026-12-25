import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';

import 'package:unum_app/src/chat/chat_setup.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/policy_page.dart';
import 'package:unum_app/src/pages/instructions_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/activity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'permission_test_helpers.dart';

class _Session implements AppSession {
  @override
  final activity = ActivityStore();
  @override
  final settingsExits = SettingsExits();
  @override
  final _Api api = _Api();
  @override
  late final queries = SessionQueries(api);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  AgentProfiles data = const AgentProfiles(
    revision: 1,
    defaultId: 'a',
    agents: [AgentProfile(id: 'a', name: 'Unum', instructions: 'original')],
  );
  AgentProfile get saved => data.agents.first;
  @override
  Future<AgentProfiles> agents() async => data;
  @override
  Future<AgentProfiles> saveAgents(AgentProfiles value) async {
    writesToInstructions++;
    await saving?.future;
    return data = value;
  }

  @override
  Future<List<McpServerInfo>> mcpServers() async => [];

  @override
  Future<List<PodSummary>> toolCapsules() async => [];

  Completer<void>? saving;
  int writesToInstructions = 0;
  @override
  Future<LlmProviders> providers() async => LlmProviders.fromJson({
    'default_id': 'initial',
    'presets': [
      if (includeCustom) {'id': 'custom', 'name': 'Custom', 'base_url': ''},
      {'id': 'go', 'name': 'Go', 'base_url': 'https://go.test'},
    ],
    'providers': [
      {
        'id': 'initial',
        'name': 'Initial connection',
        'preset': 'custom',
        'base_url': 'https://example.test',
        'model': 'test',
        'key_source': 'vault',
        'header_names': [],
      },
    ],
  });
  final previews = <PutLlmProvider>[];
  final result = Completer<List<String>>();
  @override
  Future<List<String>> models({
    String? setupCode,
    required PutLlmProvider provider,
    required bool useServerKey,
  }) {
    expect(useServerKey, isFalse);
    expect(provider.keepCredentials, isFalse);
    previews.add(provider);
    return result.future;
  }

  bool includeCustom = true;
  String? defaultModel;
  @override
  Future<List<String>> providerModels(String id) async => ['test', 'vendor/other-1'];
  @override
  Future<LlmProviders> setDefaultModel(String id, String model) async {
    defaultModel = '$id:$model';
    return providers();
  }

  PutLlmProvider? submitted;
  @override
  Future<LlmProviders> saveProvider(PutLlmProvider provider, {String? id}) async {
    submitted = provider;
    return providers();
  }

  final writes = <ToolPolicy>[];
  final response = Completer<ToolPolicy>();

  @override
  Future<ToolPolicy> policy() async => ToolPolicy(
    rules: {
      'env_*': 'ask',
      'env_ex*': 'deny',
      'env_write_file': 'auto',
      'custom': 'deny',
      'skill:*': 'deny',
      'skill:review': 'ask',
    },
    mode: 'auto',
  );

  @override
  Future<ToolPolicy> savePolicy(ToolPolicy next) {
    writes.add(next);
    return response.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('header chat setup matches the adjacent search button at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final session = _Session();
      addTearDown(session.queries.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: AppDensity(
              child: TRPaneHeader.standard(
                title: TRPaneTitle.text('Long chat title ' * 15),
                trailing: TRPaneTrailing.icons(
                  ChatSetup(
                    session: session,
                    agents: const [],
                    agent: null,
                    selection: null,
                    onChanged: (_) {},
                  ),
                  TRIconButton(label: 'Search', icon: const Icon(Icons.search), onPressed: () {}),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final select = tester.getRect(
        find.descendant(of: find.byType(ChatSetup), matching: find.byType(TRIconButton)),
      );
      final search = tester.getRect(find.byType(TRIconButton).last);
      expect(select.size, search.size);
      expect(select.center.dy, search.center.dy);
      expect(select.right, lessThanOrEqualTo(search.left));
    });
  }

  testWidgets('system back goes from detail to settings to chat instead of exiting', (tester) async {
    final router = GoRouter(
      initialLocation: '/settings/notes',
      routes: [
        GoRoute(path: Routes.chat, builder: (_, _) => const Text('chat')),
        ShellRoute(
          builder: (_, _, child) => child,
          routes: [
            GoRoute(
              path: Routes.settings,
              pageBuilder: (context, state) =>
                  settingsPage(context, key: state.pageKey, isIndex: true, child: const Text('index')),
              routes: [
                GoRoute(
                  path: 'notes',
                  pageBuilder: (context, state) =>
                      settingsPage(context, key: state.pageKey, child: const Text('notes')),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    expect(find.text('notes'), findsOneWidget);
    for (final page in ['index', 'chat']) {
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(find.text(page), findsOneWidget);
    }
    expect(await router.routerDelegate.popRoute(), isFalse);
  });

  for (final theme in [TinyrackTheme.light(), TinyrackTheme.dark()]) {
    testWidgets('settings pages stay opaque during predictive back (${theme.brightness})', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const index = ValueKey('index');
      const detail = ValueKey('detail');
      await tester.pumpWidget(
        MaterialApp(
          theme: theme.copyWith(platform: TargetPlatform.android),
          home: Builder(
            builder: (context) => Navigator(
              pages: [
                for (final key in [index, detail])
                  settingsPage(
                    context,
                    key: key,
                    child: SizedBox(key: key),
                  ),
              ],
              onDidRemovePage: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final route = ModalRoute.of(tester.element(find.byKey(detail)))!;
      route.handleStartBackGesture();
      route.handleUpdateBackGestureProgress(progress: 0.5);
      await tester.pump();
      for (final key in [index, detail]) {
        final surface = find.ancestor(of: find.byKey(key), matching: find.byType(ColoredBox)).first;
        final color = tester.widget<ColoredBox>(surface).color;
        expect(color, theme.scaffoldBackgroundColor);
        expect(color.a, 1.0);
        expect(tester.getSize(surface), const Size(390, 844));
      }
      route.handleCancelBackGesture();
      await tester.pumpAndSettle();
      expect(find.byKey(detail), findsOneWidget);
    });
  }

  testWidgets('split settings headers share resting bounds and title centre', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: TRAdaptiveLayoutScope(
            widthClass: TRAdaptiveWidthClass.expanded,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TRUiDensityScope(
                    controlSize: TRUiSize.lg,
                    child: TRFloatingPane(
                      header: TRPaneHeader.standard(title: TRPaneTitle.text('Settings')),
                      body: const SizedBox.shrink(),
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: TRUiDensityScope(
                    controlSize: TRUiSize.md,
                    child: ModelSettings(session: _Session()),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final headers = find.byType(TRPaneHeader);
    expect(tester.getBottomLeft(headers.last).dy, tester.getBottomLeft(headers.first).dy);
    expect(tester.getCenter(find.text('Language model')).dy, tester.getCenter(find.text('Settings')).dy);
  });

  testWidgets('two saves share one write and back cannot dismiss a pending save', (t) async {
    final session = _Session();
    addTearDown(session.queries.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: InstructionsPage(session: session, id: 'a'),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).at(2), 'draft');
    await t.pumpAndSettle();
    final save = t.widget<TRButton>(find.widgetWithText(TRButton, 'Save')).onPressed!;
    final pending = session.api.saving = Completer<void>();
    save();
    save();
    await t.pump();
    expect(session.api.writesToInstructions, 1);
    expect(await session.settingsExits.check(SettingsDraft.instructions), isFalse);
    pending.completeError(const ApiException(500, 'Write failed'));
    await t.pumpAndSettle();
    expect(find.text('Write failed'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    final first = session.settingsExits.check(SettingsDraft.instructions);
    final second = session.settingsExits.check(SettingsDraft.instructions);
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsOneWidget);
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
    await t.pumpAndSettle();
    expect(await first, isFalse);
    expect(await second, isFalse);
    session.api.saving = null;
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(session.api.saved.instructions, 'draft');
    expect(await session.settingsExits.check(SettingsDraft.instructions), isTrue);
  });
  test('disposing an outgoing editor cannot unguard its replacement', () async {
    final exits = SettingsExits();
    final leave = exits.register(SettingsDraft.note, () async => true);
    final release = exits.register(SettingsDraft.note, () async => false);
    leave();
    expect(await exits.check(SettingsDraft.note), isFalse);
    expect(await exits.check(SettingsDraft.skill), isTrue);
    release();
    expect(await exits.check(SettingsDraft.note), isTrue);
  });
  testWidgets('instructions count Unicode and preserve disabled text without footer actions', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: InstructionsPage(session: session, id: 'a'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byType(EditableText).at(2);
    Future<void> press(String name) async {
      final button = find.widgetWithText(TRButton, name).last;
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    await tester.enterText(field, '🍎' * 16001);
    await tester.pumpAndSettle();
    expect(find.textContaining('16001 / 16000'), findsOneWidget);
    expect(tester.widget<TRButton>(find.widgetWithText(TRButton, 'Save')).onPressed, isNull);
    expect(find.text('Cancel'), findsNothing);
    expect(find.text('Reset'), findsNothing);
    await tester.enterText(field, 'original');
    await tester.ensureVisible(find.text('Use custom instructions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use custom instructions'));
    await tester.pumpAndSettle();
    await press('Save');
    expect(session.api.saved.enabled, isFalse);
    expect(session.api.saved.instructions, 'original');
  });
  testWidgets('agent editing is saved with the instructions and needs them enabled', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: InstructionsPage(session: session, id: 'a'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    TRSwitch edit() => tester.widget<TRSwitch>(
      find.descendant(
        of: find.widgetWithText(TRNavigationRow, 'Let Unum edit instructions'),
        matching: find.byType(TRSwitch),
      ),
    );
    expect(find.byType(TRSwitch), findsNWidgets(5));
    expect(edit().checked, isFalse);
    await tester.ensureVisible(find.text('Let Unum edit instructions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Let Unum edit instructions'));
    await tester.pumpAndSettle();
    expect(edit().checked, isTrue);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(session.api.saved.agentEdit, isTrue);
    expect(session.api.saved.toJson()['agent_edit'], isTrue);
    // Turning instructions off also turns off and locks agent editing.
    await tester.ensureVisible(find.text('Use custom instructions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use custom instructions'));
    await tester.pumpAndSettle();
    expect(edit().checked, isFalse);
    expect(edit().onCheckedChange == null || edit().disabled, isTrue);
  });
  testWidgets('phone model settings keep Add provider beside the title', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // Older servers may omit the custom preset from the catalog.
    final session = _Session()..api.includeCustom = false;
    addTearDown(session.queries.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: AppDensity(
            child: ModelSettings(session: session, leading: const SizedBox.square(dimension: 48)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final add = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add provider');
    expect(tester.widget<TRIconButton>(add).intent, TRIntent.neutral);
    expect(tester.widget<TRIconButton>(add).appearance, TRAppearance.ghost);
    expect(tester.getCenter(add).dy, tester.getCenter(find.text('Language model')).dy);
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byType(TRDialog), findsNothing);
    expect(find.byType(TREditor), findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, 'Local');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Local'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, '');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(TREditor), findsNothing);
  });
  testWidgets('the first provider uses the standard settings list', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ModelSettings(session: _Session())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Initial connection'), findsWidgets);
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add provider'), findsOneWidget);
    expect(find.text('Default model'), findsWidgets);
    expect(find.text('Use'), findsNothing);
    expect(find.byType(EditableText), findsNothing);
  });
  testWidgets('provider row edits directly and only replaces a saved key on input', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ModelSettings(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TRMenu), findsNothing);
    for (final value in ['', '   ', ' replacement ']) {
      await tester.tap(find.text('Initial connection').last);
      await tester.pumpAndSettle();
      expect(find.text('Edit provider'), findsOneWidget);
      expect(find.text('Remove'), findsNothing);
      expect(find.textContaining('Leave blank'), findsOneWidget);
      final fields = find.byType(EditableText);
      final key = fields.at(2);
      expect(tester.widget<EditableText>(key).controller.text, isEmpty);
      expect(tester.widget<EditableText>(key).obscureText, isTrue);
      if (value.isNotEmpty) await tester.enterText(key, value);
      await tester.tap(find.text('Save changes'));
      await tester.pumpAndSettle();
      final body = session.api.submitted!.toJson();
      expect(body['keep_credentials'], value.trim().isEmpty);
      expect(body.containsKey('api_key'), value.trim().isNotEmpty);
      if (value.trim().isNotEmpty) expect(body['api_key'], 'replacement');
      session.api.submitted = null;
    }
    await tester.tap(find.text('Initial connection').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).at(1), 'https://changed.test');
    await tester.tap(find.text('Save changes'));
    await tester.pumpAndSettle();
    expect(session.api.submitted, isNull);
    expect(find.text(currentMessages.providerCredentialsRequired), findsOneWidget);
  });
  testWidgets('the default model is one select over the providers\' raw model IDs', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ModelSettings(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    final select = tester.widget<TRSelect<({String provider, String model})>>(
      find.byType(TRSelect<({String provider, String model})>),
    );
    expect(select.items.map((i) => i.label), ['test', 'vendor/other-1']);
    expect(select.items.every((i) => i.description == null), isTrue);
    expect(select.filter!(select.items.first, 'Initial connection'), isTrue);
    select.onValueChange!((provider: 'initial', model: 'vendor/other-1'));
    await tester.pumpAndSettle();
    expect(session.api.defaultModel, 'initial:vendor/other-1');
  });
  for (final scenario in ['select', 'stale', 'empty', 'failed']) {
    testWidgets('new provider preview: $scenario', (t) async {
      final session = _Session();
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(body: ModelSettings(session: session)),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add provider'));
      await t.pumpAndSettle();
      final selects = find.descendant(of: find.byType(TRDialog), matching: find.byType(TRSelect<String>));
      final fields = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
      t.widget<TRSelect<String>>(selects.first).onValueChange!('go');
      await t.pumpAndSettle();
      await t.enterText(fields.at(2), 'test-only');
      expect(session.api.previews, isEmpty);
      expect(fields, findsNWidgets(3));
      await t.ensureVisible(find.text('Load models'));
      await t.pumpAndSettle();
      await t.tap(find.text('Load models'));
      await t.pump();
      expect(session.api.previews.single.baseUrl, 'https://go.test');
      expect(session.api.previews.single.apiKey, 'test-only');
      if (scenario == 'stale') await t.enterText(fields.at(1), 'https://other.test');
      if (scenario == 'failed') {
        session.api.result.completeError(ApiException(502, 'mock'));
      } else {
        session.api.result.complete(scenario == 'empty' ? [] : ['one', 'two', 'one']);
      }
      await t.pumpAndSettle();
      expect(session.api.submitted, isNull);
      if (scenario == 'select') {
        final list = t.widget<TRSelect<String>>(selects.last);
        expect(list.items.map((i) => i.value), ['one', 'two']);
        expect(list.value, isNull);
        expect(list.searchPlaceholder, 'Search models');
        expect(list.noResultsText, 'No model matches');
        list.onValueChange!('two');
        await t.pumpAndSettle();
        await t.tap(find.text('Add'));
        await t.pumpAndSettle();
        expect(session.api.submitted?.model, 'two');
      } else {
        expect(selects, findsNWidgets(3));
        if (scenario == 'stale') {
          expect(t.widget<EditableText>(fields.at(2)).controller.text, isEmpty);
        } else {
          expect(find.text('Model ID'), findsOneWidget);
        }
      }
    });
  }
  testWidgets('changing presets clears credentials and fills the new URL', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ModelSettings(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add provider'));
    await tester.pumpAndSettle();
    final fields = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
    await tester.enterText(fields.at(2), 'first-key');
    await tester.enterText(fields.at(1), 'https://other.test');
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(fields.at(2)).controller.text, isEmpty);
    await tester.enterText(fields.at(2), 'previous-key');
    final preset = find.descendant(of: find.byType(TRDialog), matching: find.byType(TRSelect<String>));
    tester.widget<TRSelect<String>>(preset.first).onValueChange!('go');
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(fields.at(2)).controller.text, isEmpty);
    await tester.ensureVisible(find.text('Enter model ID'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Enter model ID'));
    await tester.pumpAndSettle();
    await tester.enterText(fields.last, 'model-one');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(session.api.submitted?.baseUrl, 'https://go.test');
    expect(session.api.submitted?.apiKey, isNull);
    expect(session.api.submitted?.model, 'model-one');
  });
  testWidgets('choosing a mode keeps exceptions, including existing denies', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: PolicySettings(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Run commands').hitTestable(), findsNothing);
    expect(find.text('Allow all'), findsOneWidget);
    final mode = find.descendant(
      of: find.byType(PermissionModePicker),
      matching: find.byType(TRSelect<String>),
    );
    expect(tester.widget<TRSelect<String>>(mode).value, 'auto');
    expect(find.textContaining('Even in Allow all'), findsNothing);
    expect(find.text('Smart'), findsNothing);
    final surface = tester.getRect(find.ancestor(of: mode, matching: find.byType(TRSettingsForm)));
    expect(tester.getRect(mode), surface);
    await tester.tapAt(Offset(surface.right - 4, surface.center.dy));
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    expect(find.textContaining('each capsule'), findsOneWidget);
    expect(find.textContaining('unless a rule requires approval or blocks'), findsOneWidget);
    expect(
      find.textContaining('Running capsules in the browser and schedule changes still require consent'),
      findsOneWidget,
    );
    await tester.ensureVisible(find.text('Smart'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Smart'));
    await tester.pumpAndSettle();

    final next = session.api.writes.single;
    expect(next.mode, 'smart');
    expect(next.rules['custom'], 'deny');
    expect(next.rules['env_*'], 'ask');
    session.api.response.complete(next);
    await tester.pumpAndSettle();
    expect(tester.widget<TRSelect<String>>(mode).value, 'smart');
    expect(find.textContaining('Even in Allow all'), findsNothing);
  });
  for (final fail in [true, false]) {
    testWidgets('permissions use confirmed server rules on ${fail ? 'failure' : 'success'}', (tester) async {
      final session = _Session();
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: TRFeedbackRegion(
            semanticLabel: 'Notifications',
            child: Scaffold(body: PolicySettings(session: session)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PermissionModePicker), findsOneWidget);
      expect(find.text('Skill permissions'), findsOneWidget);
      await pressPermission(tester, 'Tool permissions');
      expect(find.byKey(const ValueKey('skill:*')), findsNothing);
      expect(permissionControl(tester, '*').value, 'inherit');
      await setPermission(tester, '*', 'deny');
      await tester.enterText(find.byType(EditableText), 'env_exec');

      await tester.pumpAndSettle();
      await setPermission(tester, 'env_exec', 'auto');
      await reviewPermissions(tester, 2);
      await pressPermission(tester, 'Cancel');
      expect(session.api.writes, isEmpty);
      await reviewPermissions(tester, 2);
      await tester.tap(find.text('Apply'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final next = session.api.writes.single;
      expect(next.rules, {...(await session.api.policy()).rules, '*': 'deny', 'env_exec': 'auto'});
      expect(permissionControl(tester, '*').enabled, isFalse);
      if (fail) {
        session.api.response.completeError(const ApiException(500, 'Not saved'));
      } else {
        session.api.response.complete(next);
      }
      await tester.pumpAndSettle();
      expect(permissionControl(tester, '*').enabled, isTrue);
      expect(permissionControl(tester, 'env_exec').value, 'auto');
      expect(find.text('Apply (2)'), fail ? findsOneWidget : findsNothing);
      if (fail) {
        expect(find.textContaining('Not saved'), findsOneWidget);
        expect(session.queries.peek(Queries.policy)!.rules.containsKey('*'), isFalse);
      } else {
        expect(session.queries.peek(Queries.policy), isNull);
      }
    });
  }
}
