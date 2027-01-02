import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/pages/home_shell.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';
import 'package:unum_app/src/widgets.dart';

import 'support/providers.dart';

const skill = {
  'id': 's',
  'name': 'Example skill',
  'enabled': true,
  'source': 'system',
  'description': 'Example',
  'files': [],
  'updated_at': 0,
  'body': 'Read only',
};
const note = {'id': 'n', 'title': 'Example note', 'content': 'Body', 'revision': 1};

class _Session extends AppSession {
  // The real toggle needs a server; routing only observes its result.
  @override
  Future<void> setDeveloper(bool enabled) async {
    developer = enabled;
    notifyListeners();
  }

  bool rejectNoteSave = false;
  final savedNotes = <Map<String, dynamic>>[];
  @override
  late final api = CoreApi(
    config!,
    client: MockClient((r) async {
      if (r.method == 'POST' && r.url.path == '/api/notes') {
        if (rejectNoteSave) return http.Response(jsonEncode({'error': 'Save failed'}), 500);
        savedNotes.add(jsonDecode(r.body) as Map<String, dynamic>);
      }
      final Object data = switch (r.url.path) {
        '/api/me' => {
          'id': 'member',
          'email': 'member@example.test',
          'display_name': 'Member',
          'role': 'admin',
          'status': 'active',
        },
        '/api/projects' => {'items': []},
        '/api/admin/users' => [],
        '/api/admin/resources' => {'revision': 1, 'settings': [], 'recent': []},
        '/api/browser/profiles' => [
          {'id': 'default', 'name': 'default', 'description': '', 'logins': []},
        ],
        '/api/schedules/unread' => 0,
        '/api/conversations/example/summary' => {
          'id': 'example',
          'title': 'Example',
          'created_at': 1,
          'updated_at': 1,
        },
        '/api/conversations/archived/count' => 0,
        '/api/conversations/archived' => {'days': 0, 'conversations': []},
        '/api/files' => {'days': 0, 'count': 0, 'bytes': 0, 'transfers': []},
        '/api/prompts' => {
          'revision': 1,
          'references': [
            {
              'id': 'compaction',
              'prompts': [
                {'id': 'main', 'content': 'Summarize'},
              ],
            },
          ],
          'blocks': [
            {
              'id': 'base',
              'kind': 'fixed',
              'name': null,
              'enabled': true,
              'content': 'Base',
              'default_content': 'Base',
              'default_changed': false,
              'variables': [],
            },
          ],
        },
        '/api/settings/providers' => providersJson(
          [providerJson('initial', name: 'Example')],
          model: ('initial', 'test'),
        ),
        '/api/agents' => const AgentProfiles(
          revision: 1,
          defaultId: 'a',
          agents: [AgentProfile(id: 'a', name: 'Unum')],
        ).toJson(),
        '/api/settings/skills' => {'access': 'read'},
        '/api/settings/mcp' => {'access': 'use'},
        '/api/settings/policy' => {'rules': {}, 'revision': 0, 'mode': 'auto'},
        '/api/settings/chat' => {
          'defaultSendMode': 'steer',
          'steeringMode': 'all',
          'followUpMode': 'one-at-a-time',
        },
        '/api/settings/features' => {'notes': 'read'},
        '/api/skills' => [skill],
        '/api/skills/s' => skill,
        '/api/notes/search' => {
          'results': [note],
          'has_more': false,
        },
        '/api/notes/n' => note,
        '/api/schedules' => {
          'settings': {'enabled': true, 'access': 'read'},
          'tasks': [
            {
              'id': 't',
              'revision': 1,
              'state': 'active',
              'next_at': 123,
              'unread': 0,
              'definition': {
                'name': 'Example task',
                'trigger': {'frequency': 'daily', 'time': '10:00', 'timezone': 'UTC'},
                'action': {'type': 'agent', 'prompt': 'test'},
              },
            },
          ],
        },
        '/api/capsules/-/library' => [
          {'id': 'demo', 'title': 'demo', 'revision': 1, 'has_view': false},
          {
            'has_view': true,
            'id': 'counter',
            'title': 'Counter',
            'description': 'Track increments',
            'revision': 1,
          },
        ],
        '/api/capsules/counter/run' => {'revision': 1, 'html': '<p>1</p>'},
        '/api/capsules' => ['demo'],
        '/api/capsules/demo' => {
          'name': 'demo',
          'manifest': {'tools': <String, dynamic>{}},
          'files': {'capsule.json': '{"tools":{}}', 'index.js': 'export default () => ({});'},
        },
        _ => [],
      };
      if (r.url.path == '/api/capsules/-/library' && r.url.queryParameters['tools'] != 'true') {
        final id = r.url.queryParameters['id'];
        final term = (r.url.queryParameters['q'] ?? '').toLowerCase();
        return http.Response(
          jsonEncode({
            'items': (data as List)
                .where(
                  (row) =>
                      (id == null || id == row['id']) &&
                      '${row['title']} ${row['description']}'.toLowerCase().contains(term),
                )
                .toList(),
          }),
          200,
        );
      }
      return http.Response(jsonEncode(data), 200);
    }),
  );
}

class _DeletionSession extends _Session {
  var count = Completer<int>();
  var reads = 0;
  final pending = Completer<void>();
  final writes = <String>[];

  @override
  Future<int> freshProjectCount(String id) {
    reads++;
    return count.future;
  }

  @override
  Future<void> deleteProject(String id) {
    writes.add('project:$id');
    return pending.future;
  }

  @override
  Future<void> deleteConversation(String id) {
    writes.add('chat:$id');
    return pending.future;
  }
}

void main() {
  for (final project in [true, false]) {
    testWidgets('home deletion holds one lane through confirmation and write: project=$project', (t) async {
      await t.binding.setSurfaceSize(const Size(1280, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final session = _DeletionSession()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..projects = [
          Project.fromJson({'id': 'p', 'name': 'Workspace', 'env': 'box', 'path': '/project'}),
        ]
        ..conversations = [
          ConversationSummary.fromJson({'id': 'c', 'title': 'Sample chat', 'created_at': 1, 'updated_at': 1}),
        ];
      Future<void> show(String location) async {
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light(),
            home: HomeShell(session: session, location: location, child: const Text('Owner')),
          ),
        );
        await t.pumpAndSettle();
      }

      Future<void> request() async {
        await t.tap(
          find.text(project ? 'Workspace' : 'Sample chat'),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await t.pumpAndSettle();
        await t.tap(find.text(project ? 'Delete project' : 'Delete'));
        await t.pumpAndSettle();
      }

      await show(Routes.chat);
      await request();
      if (project) {
        await request();
        expect(session.reads, 1);
        await show(Routes.settings);
        session.count.complete(2);
        await t.pumpAndSettle();
        expect(find.byType(TRAlertDialog), findsNothing);
        await show(Routes.chat);
        await request();
        expect(find.textContaining('2 conversations'), findsOneWidget);
        expect(find.textContaining('/project'), findsOneWidget);
      }
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(session.writes, isEmpty);
      await request();
      expect(find.byType(TRAlertDialog, skipOffstage: false), findsOneWidget);
      final approve = t.widget<TRButton>(find.widgetWithText(TRButton, 'Delete')).onPressed!;
      approve();
      approve();
      await t.pumpAndSettle();
      expect(find.text('Owner'), findsOneWidget);
      await request();
      expect(find.byType(TRAlertDialog), findsNothing);
      expect(session.writes, [project ? 'project:p' : 'chat:c']);
      if (project) expect(session.reads, 3);
      session.pending.complete();
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (push, updates) in [(false, 0), (false, 3), (true, 0), (true, 3)]) {
    testWidgets('$updates session updates keep a capsule just launched open: push=$push', (t) async {
      final session = _Session()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..projects = []
        ..conversations = [];
      final router = buildRouter(session)..go(Routes.capsules);
      addTearDown(router.dispose);
      await t.pumpWidget(
        MaterialApp.router(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          routerConfig: router,
        ),
      );
      await t.pumpAndSettle();
      if (push) {
        unawaited(router.push<void>(Routes.capsule('counter'), extra: CapsuleLaunch('counter', 1)));
      } else {
        await t.tap(find.text('Counter'));
      }
      // The first list of chats arrives after the tap, as right after startup.
      for (var i = 0; i < 3; i++) {
        await t.pump(const Duration(milliseconds: 20));
        if (i < updates) session.notifyListeners();
      }
      await t.pumpAndSettle();
      expect(find.text('Open capsule'), findsNothing);
      expect(find.text('Internet access'), findsNothing);
      expect(find.text('1'), findsOneWidget);
      // Closing it leaves, and nothing launches it again.
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Back').last);
      await t.pumpAndSettle();
      expect(find.text('Counter'), findsOneWidget);
      expect(router.routeInformationProvider.value.uri.path, Routes.capsules);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  test('a launch survives a session update but never a reload', () {
    final extras = RouteExtras();
    final launch = CapsuleLaunch('counter', 1);
    final saved = extras.encode(launch);
    expect(extras.decode(saved), same(launch));
    expect(extras.encode(launch), saved);
    expect(extras.encode(CapsuleLaunch('counter', 1)), isNot(saved));
    expect(jsonEncode(saved), isNot(contains('counter')));
    expect(RouteExtras().decode(saved), isNull);
    expect(extras.decode(extras.encode(true)), true);
    expect(extras.decode(extras.encode(null)), isNull);
    expect(extras.decode(extras.encode(Object())), isNull);
  });

  testWidgets('sidebar knows its full range before scrolling past a tall project group', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 480);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final session = _Session()
      ..stage = AppStage.ready
      ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
      ..projects = [
        for (var i = 0; i < 18; i++)
          Project.fromJson({'id': 'p$i', 'name': 'Project $i', 'env': 'box', 'path': '/project$i'}),
      ]
      ..conversations = [
        for (var i = 0; i < 24; i++)
          ConversationSummary.fromJson({'id': '$i', 'title': 'Chat $i', 'created_at': 1, 'updated_at': 1}),
      ];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: HomeShell(session: session, location: Routes.chat, child: HomeShell.menuButton),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    final list = find.byKey(const PageStorageKey('sidebar'));
    final position = t
        .state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable)).first)
        .position;
    final initial = position.maxScrollExtent;
    expect(initial, greaterThan(0));
    position.jumpTo(initial);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(position.maxScrollExtent, closeTo(initial, 0.01));
    expect(position.extentAfter, 0);
    expect(find.text('Chat 23').hitTestable(), findsOneWidget);
  });

  testWidgets('scrolled phone sidebar keeps the footer throughout the swipe and route handoff', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final session = _Session()
      ..stage = AppStage.ready
      ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
      ..projects = []
      ..conversations = [
        ConversationSummary.fromJson({
          'id': 'main',
          'title': 'Unum',
          'is_main': true,
          'created_at': 1,
          'updated_at': 1,
        }),
        for (var i = 0; i < 30; i++)
          ConversationSummary.fromJson({'id': '$i', 'title': 'Chat $i', 'created_at': 1, 'updated_at': 1}),
      ];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: HomeShell(session: session, location: Routes.chat, child: HomeShell.menuButton),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byType(TRAppShellTrigger));
    await t.pumpAndSettle();
    final main = find.ancestor(of: find.text('Unum'), matching: find.byType(TRNavigationRow));
    // Hit testing alone cannot detect a transparent header fade.
    expect(find.ancestor(of: main, matching: find.byType(ShaderMask)), findsNothing);
    expect(main.hitTestable(), findsOneWidget);
    expect(t.getTopLeft(main).dy, TRSpacing.medium);
    expect(t.getTopLeft(main).dy, lessThan(t.getTopLeft(find.text('Search')).dy));
    void expectPinnedFooter() {
      expect(find.byType(TRAppShellClose), findsOneWidget);
      expect(
        find.ancestor(of: find.byType(TRAppShellClose), matching: find.byType(Scrollable)),
        findsNothing,
      );
    }

    final list = find.byKey(const PageStorageKey('sidebar'));
    final position = t
        .state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable)).first)
        .position;
    position.jumpTo(position.maxScrollExtent);
    await t.pumpAndSettle();
    expectPinnedFooter();
    expect(main.hitTestable(), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final swipe = await t.startGesture(const Offset(60, 400));
    await swipe.moveBy(const Offset(300, 0));
    await t.pump();
    expectPinnedFooter();
    await swipe.up();
    // The swipe preview is replaced by a modal route after the spring settles.
    // Skipping directly to pumpAndSettle misses a one-frame flash at handoff.
    final preview = t.element(list);
    do {
      await t.pump(const Duration(milliseconds: 16));
      expectPinnedFooter();
    } while (t.binding.hasScheduledFrame);
    expect(t.element(list), isNot(same(preview)));
  });

  for (final (width, rotate) in [(390.0, false), (650.0, false), (390.0, true), (650.0, true)]) {
    testWidgets('phone gallery owns horizontal swipes at $width (rotate: $rotate)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = rotate ? const Size(844, 390) : Size(width, 800);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = _Session()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test');
      final files = [
        for (final name in ['first', 'second'])
          FileSource.memory(
            '$name.png',
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
            ),
          ),
      ];
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: HomeShell(
            session: session,
            location: Routes.chat,
            child: FileWorkspace(
              child: Builder(
                builder: (context) => Center(
                  child: TRButton(
                    onPressed: () => viewFile(context, files.last, gallery: files),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Open'));
      await t.pumpAndSettle();
      if (rotate) {
        t.view.physicalSize = Size(width, 800);
        await t.pumpAndSettle();
      }
      expect(find.text('2 / 2'), findsOneWidget);
      final right = Offset(width * .65, 0);
      final start = Offset(width * .15, 400);
      await t.dragFrom(start, right);
      await t.pumpAndSettle();
      expect(find.byType(TRAppShellSidebar), findsNothing);
      expect(find.text('1 / 2'), findsOneWidget);
      // A swipe past the first file must not fall through to the drawer.
      await t.dragFrom(start, right);
      await t.pumpAndSettle();
      expect(find.byType(TRAppShellSidebar), findsNothing);
      expect(find.text('1 / 2'), findsOneWidget);
      await t.dragFrom(start + right, -right);
      await t.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      await t.dragFrom(start, right);
      await t.pumpAndSettle();
      expect(find.byType(TRAppShellSidebar), findsOneWidget);
    });
  }

  testWidgets('rotating a touch phone keeps the drawer open and the main view mounted', (t) async {
    const portrait = Size(390, 844);
    const landscape = Size(844, 390);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = portrait;
    addTearDown(t.view.reset);
    final session = _Session()
      ..stage = AppStage.ready
      ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
      ..projects = []
      ..conversations = [];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.android),
        builder: (_, child) => AppDensity(child: child!),
        home: HomeShell(session: session, location: Routes.chat, child: HomeShell.menuButton),
      ),
    );
    await t.pumpAndSettle();
    final trigger = find.byType(TRAppShellTrigger);
    final main = t.element(trigger);
    final sidebar = find.byType(TRAppShellSidebar);
    await t.tap(trigger);
    await t.pumpAndSettle();
    for (final size in [portrait, landscape, portrait, landscape]) {
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(t.getSize(sidebar).width, size == portrait ? 390 : 384);
      expect(find.byType(TRAppShellClose), findsOneWidget);
      final presentation = TRSelectPresentation.adaptive(t.element(sidebar));
      expect(presentation is TRSelectSheetPresentation, size == portrait);
    }
    await t.tap(find.byType(TRAppShellClose));
    await t.pumpAndSettle();
    expect(sidebar, findsNothing);
    expect(t.element(trigger), same(main));
    expect(t.takeException(), isNull);
  });

  testWidgets('phone navigation opens by header tap with IME or deliberate right swipe', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final session = _Session()
      ..stage = AppStage.ready
      ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
      ..projects = [
        Project.fromJson({'id': 'p', 'name': 'Workspace', 'env': 'box', 'path': '/project'}),
      ]
      ..conversations = [
        for (final name in ['Project chat', 'General chat'])
          ConversationSummary.fromJson({
            'id': name,
            'title': name,
            'created_at': 1,
            'updated_at': 1,
            if (name == 'Project chat') 'project': 'p',
          }),
      ];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        builder: (_, child) => AppDensity(child: child!),
        home: HomeShell(
          session: session,
          location: Routes.chat,
          child: Column(
            children: [
              TRPaneHeader.standard(
                leading: TRPaneLeading.custom(HomeShell.menuButton),
                title: const TRPaneTitle.text('Chat'),
              ),
              const SizedBox(
                height: 120,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(width: 900, height: 120),
                ),
              ),
              const Expanded(child: SizedBox.expand()),
            ],
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final controller = t.widget<TRAppShell>(find.byType(TRAppShell)).controller!;
    addTearDown(t.view.resetViewInsets);
    t.view.viewInsets = const FakeViewPadding(bottom: 280);
    await t.pumpAndSettle();
    await t.tap(find.byType(TRAppShellTrigger));
    await t.pumpAndSettle();
    expect(controller.mobileOpen, isTrue);
    t.view.resetViewInsets();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(controller.mobileOpen, isFalse);
    const start = Offset(120, 400);
    const right = Offset(220, 0);
    await t.dragFrom(
      t.getCenter(
        find
            .byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal)
            .last,
      ),
      right,
    );
    await t.pumpAndSettle();
    expect(controller.mobileOpen, isFalse);
    for (final delta in [const Offset(40, 0), const Offset(0, 150), -right]) {
      await t.dragFrom(start, delta);
      await t.pumpAndSettle();
      expect(controller.mobileOpen, isFalse);
    }
    final drag = await t.startGesture(start);
    await drag.moveBy(const Offset(110, 0));
    await t.pump();
    expect(t.getRect(find.byType(TRAppShellSidebar)).right, closeTo(110, 1));
    expect(controller.mobileOpen, isFalse);
    await drag.moveBy(const Offset(110, 0));
    await drag.up();
    await t.pumpAndSettle();
    expect(controller.mobileOpen, isTrue);
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Settings'), findsOneWidget);
    expect(t.getSize(find.byType(TRAppShellSidebar)).width, 390);
    expect(find.byType(TRMenu), findsNothing);
    final add = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add project');
    expect(add, findsOneWidget);
    expect(find.text('Add project'), findsNothing);
    expect(t.getCenter(add).dy, closeTo(t.getCenter(find.text('Projects')).dy, 1));
    expect(t.getCenter(add).dx, greaterThan(t.getCenter(find.text('Projects')).dx));
    await t.longPress(find.text('Workspace'));
    await t.pumpAndSettle();
    expect(find.byType(TRDrawer), findsOneWidget);
    expect(find.text('Delete project'), findsOneWidget);
    expect(find.descendant(of: find.byType(TRDrawer), matching: find.text('New chat')), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Project chat'), findsNothing);
    await t.tap(find.text('Workspace'));
    await t.pumpAndSettle();
    expect(find.ancestor(of: find.text('New chat'), matching: find.byType(TRNavigationRow)), findsOneWidget);
    for (final name in ['Project chat', 'General chat']) {
      final row = find.ancestor(of: find.text(name), matching: find.byType(TRNavigationRow));
      expect(row, findsOneWidget, reason: name);
      expect(t.getSize(row).height, TRControlMetrics.heightOf(TRUiSize.xl));
      await t.longPress(row);
      await t.pumpAndSettle();
      expect(find.text('Delete'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }
    await t.dragFrom(start, -right);
    await t.pumpAndSettle();
    expect(controller.mobileOpen, isFalse);
    await t.dragFrom(start, right);
    await t.pumpAndSettle();
    expect(find.text('Project chat'), findsOneWidget);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('secondary click opens one project menu at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = _Session()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..projects = [
          Project.fromJson({'id': 'p', 'name': 'Workspace', 'env': 'box', 'path': '/project'}),
        ]
        ..conversations = [
          ConversationSummary.fromJson({'id': 'c', 'title': 'Chat', 'created_at': 1, 'updated_at': 1}),
        ];
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: HomeShell(session: session, location: Routes.chat, child: HomeShell.menuButton),
        ),
      );
      await t.pumpAndSettle();
      if (width < 600) {
        await t.tap(find.byType(TRAppShellTrigger));
        await t.pumpAndSettle();
      }
      await t.tap(find.text('Workspace'), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await t.pumpAndSettle();
      expect(find.text('Delete project'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.text('Delete project'), findsNothing);
    });

    testWidgets('only project actions preselect a project for new chats at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = _Session()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..projects = [
          Project.fromJson({'id': 'p', 'name': 'Workspace', 'env': 'box', 'path': '/project'}),
        ]
        ..conversations = [
          ConversationSummary.fromJson({
            'id': 'example',
            'title': 'Example',
            'project': 'p',
            'created_at': 1,
            'updated_at': 1,
          }),
        ];
      final router = buildRouter(session)..go(Routes.conversation('example'));
      addTearDown(router.dispose);
      await t.pumpWidget(
        MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
        ),
      );
      await t.pumpAndSettle();

      Future<void> openSidebar() async {
        if (width < 600) {
          await t.tap(find.byType(TRAppShellTrigger));
          await t.pumpAndSettle();
        }
      }

      Future<void> newGeneralChat() async {
        await openSidebar();
        await t.tap(find.byIcon(LucideIcons.squarePen));
        await t.pumpAndSettle();
        expect(router.state.uri.path, Routes.chat);
      }

      await newGeneralChat();
      await openSidebar();
      if (width < 600) {
        await t.longPress(find.text('Workspace'));
        await t.pumpAndSettle();
        await t.tap(find.descendant(of: find.byType(TRDrawer), matching: find.text('New chat')));
      } else {
        await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'New chat in Workspace'));
      }
      await t.pumpAndSettle();
      expect(router.state.uri.path, Routes.project('p'));
      await newGeneralChat();
    });

    group('prompts live in developer options at $width', () {
      const list = '/settings/developer/prompts';
      const pages = [
        list,
        '$list/system',
        '$list/system/base',
        '$list/system/new',
        '$list/compaction',
        '$list/compaction/main',
      ];
      Future<(_Session, GoRouter)> open(WidgetTester t, String path, {bool developer = true}) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = Size(width, width < 600 ? 844 : 1400);
        addTearDown(t.view.reset);
        final session = _Session()
          ..stage = AppStage.ready
          ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
          ..developer = developer
          ..projects = []
          ..conversations = []
          ..initialRoute = path;
        final router = buildRouter(session);
        addTearDown(router.dispose);
        await t.pumpWidget(
          MaterialApp.router(
            builder: (_, child) => AppDensity(child: child!),
            routerConfig: router,
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light().copyWith(
              platform: width < 600 ? TargetPlatform.android : TargetPlatform.windows,
            ),
          ),
        );
        await t.pumpAndSettle();
        return (session, router);
      }

      Future<void> back(WidgetTester t) async {
        final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label.startsWith('Back')).last;
        await t.tap(button);
        await t.pumpAndSettle();
      }

      testWidgets('the row opens them and Back returns step by step', (t) async {
        final (_, router) = await open(t, '/settings/developer');
        await t.tap(find.text('Prompts'));
        await t.pumpAndSettle();
        expect(router.state.uri.path, list);
        if (width >= 600) {
          // The last group may not be built until the lazy sidebar scrolls.
          final sidebar = find.byType(SettingsCategoryList);
          await t.scrollUntilVisible(
            find.descendant(of: sidebar, matching: find.text('Developer options')),
            240,
            scrollable: find.descendant(of: sidebar, matching: find.byType(Scrollable)).first,
          );
          await t.pumpAndSettle();
          final rows = t.widgetList<TRNavigationRow>(
            find.descendant(of: sidebar, matching: find.byType(TRNavigationRow)),
          );
          expect(rows.where((r) => r.selected).map((r) => (r.label as Text).data), ['Developer options']);
          expect(rows.map((r) => (r.label as Text).data), isNot(contains('Prompts')));
        }
        for (final (group, name, prompt, id) in [
          ('system', 'System prompts', 'Core principles', 'base'),
          ('compaction', 'Compaction prompts', 'Summary rules', 'main'),
        ]) {
          await t.tap(find.text(name));
          await t.pumpAndSettle();
          expect(router.state.uri.path, '$list/$group');
          await t.tap(find.text(prompt));
          await t.pumpAndSettle();
          expect(router.state.uri.path, '$list/$group/$id');
          await back(t);
          expect(router.state.uri.path, '$list/$group');
          await back(t);
          expect(router.state.uri.path, list);
        }
        await back(t);
        expect(router.state.uri.path, '/settings/developer');
      });

      for (final path in pages) {
        testWidgets('cold $path keeps its parents', (t) async {
          final (_, router) = await open(t, path);
          expect(router.state.uri.path, path);
          expect(t.takeException(), isNull);
          for (var at = path; at != '/settings/developer';) {
            at = at.substring(0, at.lastIndexOf('/'));
            await back(t);
            expect(router.state.uri.path, at);
          }
        });
      }

      testWidgets('every address is closed while developer options are off', (t) async {
        final (session, router) = await open(t, list, developer: false);
        expect(router.state.uri.path, '/settings');
        for (final path in [
          ...pages,
          '/settings/developer',
          '/search/settings/developer',
          '/settings/search/developer',
          for (final page in pages) '/search$page',
        ]) {
          router.go('/settings/about');
          await t.pumpAndSettle();
          router.go(path);
          await t.pumpAndSettle();
          expect(router.state.uri.path, '/settings', reason: path);
        }
        await session.setDeveloper(true);
        router.go(list);
        await t.pumpAndSettle();
        expect(router.state.uri.path, list);
        await session.setDeveloper(false);
        await t.pumpAndSettle();
        expect(router.state.uri.path, '/settings');
      });

      testWidgets('turning developer options off keeps an unsaved draft until it is discarded', (t) async {
        final (session, router) = await open(t, '$list/system/base');
        await t.enterText(find.byType(EditableText).last, 'unsaved draft');
        await t.pumpAndSettle();
        await session.setDeveloper(false);
        await t.pumpAndSettle();
        expect(find.text('Discard changes?'), findsOneWidget);
        await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
        await t.pumpAndSettle();
        expect(find.text('unsaved draft'), findsOneWidget);
        router.go('/settings/about');
        await t.pumpAndSettle();
        await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Discard')));
        await t.pumpAndSettle();
        expect(router.state.uri.path, '/settings/about');
      });
    });

    testWidgets('production router: every category and detail at $width', (t) async {
      // Match MediaQuery and layout constraints. setSurfaceSize alone leaves
      // the desktop sidebar active inside a phone-sized render surface.
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = _Session()
        ..stage = AppStage.ready
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..developer = true
        ..projects = []
        ..conversations = [];
      final router = buildRouter(session)..go('/settings');
      addTearDown(router.dispose);
      // handlePopRoute alone bypasses Android's decision to send Back to Flutter.
      bool? frameworkHandlesBack;
      await t.pumpWidget(
        MaterialApp.router(
          onNavigationNotification: (notification) {
            frameworkHandlesBack = notification.canHandlePop;
            return true;
          },
          builder: (_, child) => KeyboardBackGuard(child: AppDensity(child: child!)),
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
        ),
      );
      Future<void> check(String path) async {
        await t.pumpAndSettle();
        expect(router.state.uri.path, path);
        expect(t.takeException(), isNull, reason: path);
      }

      Future<void> back(String path, {bool header = false}) async {
        if (header) {
          final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label.startsWith('Back')).last;
          // Keep the IME inset through the whole tap and route transition.
          if (width < 600) {
            t.view.viewInsets = const FakeViewPadding(bottom: 280);
            await t.pumpAndSettle();
          }
          await t.tap(button);
        } else {
          expect(frameworkHandlesBack, isTrue, reason: 'Android must deliver Back from ${router.state.uri}');
          expect(await t.binding.handlePopRoute(), isTrue);
        }
        await check(path);
        if (header && width < 600) {
          t.view.resetViewInsets();
          await t.pumpAndSettle();
        }
      }

      addTearDown(t.view.resetViewInsets);
      await check('/settings');
      final search = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Search settings');
      final headerHeight = t.getSize(search).height;
      void checkHeaderActions(String url) {
        final buttons = find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRButton));
        for (final button in buttons.evaluate()) {
          expect(t.getSize(find.byWidget(button.widget)).height, headerHeight, reason: url);
        }
      }

      await t.tap(search);
      await t.pumpAndSettle();
      final filter = find.descendant(
        of: find.byType(SettingsSearchPage),
        matching: find.byType(EditableText),
      );
      await t.enterText(filter, 'signed-in devices');
      await t.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(SettingsSearchPage), matching: find.text('Account')),
        findsOneWidget,
      );
      await t.enterText(filter, 'no-such-setting');
      await t.pumpAndSettle();
      expect(find.text('No matching settings'), findsOneWidget);
      await back('/settings', header: true);
      await check('/settings');
      expect(filter, findsNothing);
      if (width < 600) {
        await t.tap(find.text('Language model'));
        await check('/settings/model');
        final route = ModalRoute.of(t.element(find.byType(SettingsCategoryPage)))!;
        expect(route.popGestureEnabled, isTrue);
        t.view.viewInsets = const FakeViewPadding(bottom: 280);
        await t.pumpAndSettle();
        expect(route.popGestureEnabled, isFalse, reason: 'Predictive Back must not animate the page');
        t.view.resetViewInsets();
        await t.pumpAndSettle();
        expect(route.popGestureEnabled, isTrue);
        for (var i = 0; i < 2; i++) {
          await t.tap(find.byType(TRSelect<ModelChoice>));
          await check('/settings/model');
          final search = find.byType(EditableText);
          expect(search, findsOneWidget);
          await t.showKeyboard(search);
          t.view.viewInsets = const FakeViewPadding(bottom: 280);
          await t.pumpAndSettle();
          if (i == 0) {
            await back('/settings/model');
          } else {
            Future<void> gesture(String method) async {
              await t.binding.defaultBinaryMessenger.handlePlatformMessage(
                'flutter/backgesture',
                const StandardMethodCodec().encodeMethodCall(
                  MethodCall(method, {
                    'touchOffset': <double>[5, 300],
                    'progress': 0.0,
                    'swipeEdge': 0,
                  }),
                ),
                (_) {},
              );
              await t.pumpAndSettle();
            }

            await gesture('startBackGesture');
            await gesture('cancelBackGesture');
            expect(t.testTextInput.isVisible, isTrue);
            await gesture('startBackGesture');
            t.view.resetViewInsets(); // IME animation finishes before commit.
            await t.pump();
            await gesture('commitBackGesture');
          }
          expect(search, findsOneWidget);
          expect(t.testTextInput.isVisible, isFalse);
          t.view.resetViewInsets();
          await t.pumpAndSettle();
          await back('/settings/model');
          expect(find.byType(EditableText), findsNothing);
          expect(frameworkHandlesBack, isTrue, reason: 'Android must deliver Back after sheet dismissal');
        }
        await back('/settings');
      }
      for (final c in SettingsCategory.destinations) {
        final url = Routes.settingsCategory(c);
        for (final header in [false, if (width < 600) true]) {
          router.go(url);
          await check(url);
          expect(t.widget<SettingsCategoryPage>(find.byType(SettingsCategoryPage)).category, c);
          checkHeaderActions(url);
          final expected = switch (c) {
            SettingsCategory.instructions || SettingsCategory.resources => Editing,
            SettingsCategory.agents => Collection,
            SettingsCategory.files || SettingsCategory.archive => Preferences,
            SettingsCategory.about => Information,
            SettingsCategory.users => Collection,
            SettingsCategory.connect ||
            SettingsCategory.thisDevice ||
            SettingsCategory.developer ||
            SettingsCategory.chat ||
            SettingsCategory.policy ||
            SettingsCategory.notes ||
            SettingsCategory.scheduledTasks ||
            SettingsCategory.general ||
            SettingsCategory.account => Preferences,
            SettingsCategory.model ||
            SettingsCategory.skills ||
            SettingsCategory.environments ||
            SettingsCategory.mcp ||
            SettingsCategory.vault ||
            SettingsCategory.browser ||
            SettingsCategory.capsules => Collection,
          };
          expect(
            t.widget<SettingsPage>(find.byType(SettingsPage)).pattern.runtimeType,
            expected,
            reason: url,
          );
          await back('/settings', header: header);
        }
      }
      for (final suffix in [
        'developer/prompts/system/base',
        'developer/prompts/system/new',
        'developer/prompts/compaction/main',
        'skills/s',
        'skills/new',
        'notes/n',
        'notes/new',
        'scheduled-tasks/new',
        'scheduled-tasks/t',
        'scheduled-tasks/t/edit',
        'scheduled-tasks/t/duplicate',
      ]) {
        final url = suffix.startsWith('notes/') || suffix.startsWith('scheduled-tasks/')
            ? '/$suffix'
            : '/settings/$suffix';
        for (final header in [false, true]) {
          router.go(url);
          await check(url);
          checkHeaderActions(url);
          final reference = suffix == 'developer/prompts/compaction/main';
          final expected = reference || suffix == 'scheduled-tasks/t' ? Detail : Editing;
          expect(
            t.widget<SettingsPage>(find.byType(SettingsPage)).pattern.runtimeType,
            expected,
            reason: url,
          );
          await back(url.substring(0, url.lastIndexOf('/')), header: header);
        }
      }
      for (final suffix in [
        'developer/prompts/system/base',
        'developer/prompts/system/new',
        'agents/a',
        'notes/new',
        'notes/n',
        'scheduled-tasks/new',
        'scheduled-tasks/t/edit',
        'scheduled-tasks/t/duplicate',
      ]) {
        final url = suffix.startsWith('notes/') || suffix.startsWith('scheduled-tasks/')
            ? '/$suffix'
            : '/settings/$suffix';
        router.go(url);
        await check(url);
        final input = suffix == 'agents/a'
            ? find.byType(EditableText).at(2)
            : find.byType(EditableText).first;
        final original = t.widget<EditableText>(input).controller.text;
        await t.enterText(input, 'unsaved draft');
        if (suffix == 'agents/a' && width >= 600) {
          t.widget<EditableText>(input).focusNode.unfocus();
          await t.pumpAndSettle();
        }
        await back(url, header: suffix != 'agents/a' || width >= 600);
        expect(find.text('Discard changes?'), findsOneWidget);
        await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
        await check(url);
        expect(t.widget<EditableText>(input).controller.text, 'unsaved draft');
        if (suffix == 'agents/a') {
          expect(t.widget<EditableText>(input).focusNode.hasPrimaryFocus, isTrue);
          expect(t.testTextInput.isVisible, isTrue);
          t.testTextInput.enterText('unsaved draft continued');
          await t.pump();
          expect(find.text('23 / 16000'), findsOneWidget);
        }
        await t.enterText(input, original);
        await back(url.substring(0, url.lastIndexOf('/')));
      }
      router.go(Routes.capsules);
      await check(Routes.capsules);
      expect(find.byType(SettingsShell), findsNothing);
      for (final path in ['/capsules/counter', '/capsules/counter/manage']) {
        router.go('$path?launch=true');
        await check(path);
        final page = t.widget<CapsulesSettings>(find.byType(CapsulesSettings));
        expect(page.name, 'counter');
        expect(page.launch, isNull);
        await back(Routes.capsules, header: path.endsWith('/manage'));
      }
      await t.tap(find.byIcon(LucideIcons.search).last);
      await t.pumpAndSettle();
      await t.enterText(find.byType(EditableText).last, 'increments');
      await t.pump(const Duration(milliseconds: 260)); // Library search debounce.
      await t.pumpAndSettle();
      expect(find.text('demo'), findsNothing);
      await t.tap(find.text('Counter'));
      await check(Routes.capsule('counter'));
      expect(find.text('1'), findsOneWidget);
      expect(find.byType(TRSwitch), findsNothing);
      await back(Routes.capsules, header: true);
      expect(t.widget<EditableText>(find.byType(EditableText).last).controller.text, 'increments');
      for (final path in [Routes.notes, Routes.schedules, Routes.files]) {
        router.go(path);
        await check(path);
        expect(find.byType(SettingsShell), findsNothing);
      }
      router.go('/notes/new');
      await check('/notes/new');
      await t.enterText(find.byType(EditableText).last, 'body only');
      for (final nextWidth in [width == 390 ? 1280.0 : 390.0, width]) {
        t.view.physicalSize = Size(nextWidth, 844);
        await check('/notes/new');
        expect(t.widget<EditableText>(find.byType(EditableText).last).controller.text, 'body only');
      }
      router.go('/settings/model');
      await t.pumpAndSettle();
      await t.tap(find.text('Discard'));
      await check('/settings/model');
      router.go('/notes/n');
      await check('/notes/n');
      await t.enterText(find.byType(EditableText).first, 'saved title');
      await t.pump(); // Rebuild the Save binding after the first change.
      session.rejectNoteSave = true;
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyS);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await check('/notes/n');
      expect(find.byType(ErrorAlert), findsOneWidget);
      await back('/notes/n');
      await t.tap(find.text('Cancel'));
      await check('/notes/n');
      expect(t.widget<EditableText>(find.byType(EditableText).first).controller.text, 'saved title');
      session.rejectNoteSave = false;
      if (width < 600) {
        t.view.viewInsets = const FakeViewPadding(bottom: 280);
        await t.pumpAndSettle();
      }
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save'));
      await check('/notes');
      t.view.resetViewInsets();
      await t.pumpAndSettle();
      expect(session.savedNotes.single, {
        'id': 'n',
        'revision': 1,
        'title': 'saved title',
        'content': 'Body',
      });
      expect(find.text('Discard changes?'), findsNothing);
      // Exercise the row callbacks too: opening a screen must change the URL.
      for (final (slug, row, id) in [
        ('skills', 'Example skill', 's'),
        ('notes', 'Example note', 'n'),
        ('capsules', 'demo', 'demo'),
        ('scheduled-tasks', 'Example task', 't'),
      ]) {
        final list = slug == 'skills' ? '/settings/$slug' : '/$slug';
        router.go(list);
        await check(list);
        if (slug == 'notes') {
          expect(find.byType(EditableText), findsNothing);
          await t.tap(find.byIcon(LucideIcons.search).last);
          await t.pumpAndSettle();
          expect(t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
          await t.enterText(find.byType(EditableText), 'Example');
          await t.pump(const Duration(milliseconds: 350));
        }
        final target = find.text(row);
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        if (slug == 'notes') {
          await check('$list/$id');
          await back(list);
          expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, 'Example');
        } else {
          await check('$list/$id');
          await back(list);
        }
      }
      router.go('/');
      await check(Routes.chat);
      router.go('/settings/skills');
      await check('/settings/skills');
      expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Import ZIP'), findsOneWidget);
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'New skill').last);
      await check('/settings/skills/new');
      await back('/settings/skills');
      await back('/settings');
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Back').last);
      await t.pump();
      await t.pump(const Duration(milliseconds: 90));
      expect(t.getTopLeft(find.byType(SettingsShell)).dx, greaterThan(0));
      await check(Routes.chat);
      expect(find.byType(SettingsShell), findsNothing);
      expect(frameworkHandlesBack, isFalse, reason: 'Return Back to Android at the chat root');
      expect(t.getSize(find.byType(TRAppShellMain).last).width, width < 600 ? width : lessThan(width));
      for (final origin in ['/c/example', '/p/example']) {
        router.go(origin);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        router.go('/settings/skills/s');
        await check('/settings/skills/s');
        await back('/settings/skills');
        await back('/settings');
        expect(await t.binding.handlePopRoute(), isTrue);
        await t.pump();
        expect(router.state.uri.path, origin);
      }
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(milliseconds: 100));
    });
  }
}
