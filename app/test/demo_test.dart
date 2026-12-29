import 'package:flutter/widgets.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

class _OfflineSession extends AppSession {
  @override
  Future<void> boot() async {
    stage = AppStage.connect;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'core.token': 'live', 'developer.server': 'live'}));
  testWidgets('scrolling a focused message offscreen does not reopen the composer', (tester) async {
    final live = _OfflineSession();
    final locale = LocaleController(await SharedPreferences.getInstance());
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      DemoHost.preview(session: live, locale: locale, initial: Scenario.find('chat.long')!),
    );
    await tester.pumpAndSettle();
    final editor = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(EditableText));
    final focus = tester.widget<EditableText>(editor).focusNode;
    await tester.tap(editor);
    await tester.pumpAndSettle();
    tester.testTextInput.hide();
    expect(focus.hasFocus, isTrue);

    // Pause before dragging so the message's selection region takes focus.
    final message = find.text('Mobile', findRichText: true);
    final element = tester.element(message);
    final gesture = await tester.startGesture(tester.getCenter(message));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 1200));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(element.mounted, isFalse);
    expect(focus.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.tap(editor);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  test('chat.new browses and creates projects in a session-local workspace', () async {
    final scenario = Scenario.find('chat.new')!;
    final s = scenario.create();
    addTearDown(s.dispose);
    final env = (await s.api.envs()).first;
    expect(env.name, 'studio-1');
    expect(env.state, 'connected');
    expect(env.createDir, isTrue);
    expect(await s.api.envDirs(env.name, '/'), ['home']);
    expect(await s.api.envDirs(env.name, '/home/alex'), ['docs', 'unum']);
    final page = await s.api.envDirPage(env.name, '/home/alex', offset: 1, limit: 1, hidden: false);
    expect(page.total, 2);
    expect(page.names, ['unum']);
    final existing = await s.createProject(name: 'Docs', env: env.name, path: '/home/alex/docs');
    final project = await s.createProject(
      name: 'Draft',
      env: env.name,
      path: '/home/alex',
      createFolder: true,
    );
    expect(project.path, '/home/alex/Draft');
    expect(await s.api.envDirs(env.name, '/home/alex'), contains('Draft'));
    expect(await s.api.envDirs(env.name, project.path), isEmpty);
    expect((await s.api.searchDirs(env.name, 'draft', false, null)).paths, [project.path]);
    expect((await s.api.projects()).map((p) => p.id), [existing.id, project.id]);
    expect((await s.api.search('Draft', scope: 'project')).items.single.id, project.id);
    await expectLater(
      s.createProject(name: 'Draft', env: env.name, path: '/home/alex', createFolder: true),
      throwsA(isA<ApiException>()),
    );
    final fresh = scenario.create();
    addTearDown(fresh.dispose);
    expect(await fresh.api.projects(), isEmpty);
    expect(await fresh.api.envDirs(env.name, '/home/alex'), isNot(contains('Draft')));
  });
  test('schedule history is stable and paginated per task', () async {
    final s = Scenario.find('settings.scheduled-tasks.detail')!.create();
    addTearDown(s.dispose);
    final tasks = (await s.api.schedules()).tasks;
    final first = await s.api.scheduleHistory(tasks.first.id);
    expect(first, hasLength(30));
    expect(first.first.state, tasks.first.last);
    expect(first.first.conversation, 'demo');
    expect(first.any((run) => run.manual), isTrue);
    final rest = await s.api.scheduleHistory(tasks.first.id, before: first.last.sequence);
    expect(rest, hasLength(2));
    expect(rest.first.at, lessThan(first.last.at));
    expect(await s.api.scheduleHistory(tasks.first.id, before: rest.last.sequence), isEmpty);
    expect((await s.api.scheduleHistory(tasks.first.id)).first.at, first.first.at);
    expect((await s.api.scheduleHistory(tasks[1].id)).first.state, 'failed');
    await expectLater(s.api.scheduleHistory('missing'), throwsA(isA<ApiException>()));
  });
  for (final mode in ['detail', 'edit', 'duplicate']) {
    testWidgets('schedule $mode cold link opens the requested task', (tester) async {
      final scenario = Scenario.fromUri(Uri.parse('/?demo=settings.scheduled-tasks.$mode'))!;
      final live = _OfflineSession();
      final locale = LocaleController(await SharedPreferences.getInstance());
      addTearDown(live.dispose);
      addTearDown(locale.dispose);
      await tester.pumpWidget(DemoHost.preview(session: live, locale: locale, initial: scenario));
      await tester.pumpAndSettle();
      if (mode == 'detail') {
        expect(find.text('Review the daily report.'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('item-0-run-0')),
          200,
          scrollable: find
              .ancestor(of: find.text('Review the daily report.'), matching: find.byType(Scrollable))
              .first,
        );
        expect(find.byType(TRDisclosureRow), findsWidgets);
      } else {
        final name = mode == 'edit' ? 'Daily review 1' : currentMessages.scheduleCopy('Daily review 1');
        final values = tester
            .widgetList<EditableText>(find.byType(EditableText))
            .map((e) => e.controller.text);
        expect(values, containsAll([name, 'Review the daily report.']));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final id in ['settings.browser', 'browser.create', 'browser.work', 'browser.reset']) {
    testWidgets('$id opens the requested browser profile surface', (t) async {
      final live = _OfflineSession();
      final locale = LocaleController(await SharedPreferences.getInstance());
      addTearDown(live.dispose);
      addTearDown(locale.dispose);
      await t.pumpWidget(DemoHost.preview(session: live, locale: locale, initial: Scenario.find(id)!));
      await t.pumpAndSettle();
      final l = currentMessages;
      switch (id) {
        case 'settings.browser':
          expect(find.text('개인'), findsOneWidget);
          expect(find.text('업무'), findsOneWidget);
          expect(find.text('사내 문서'), findsNothing);
        case 'browser.create':
          expect(find.byType(EditableText), findsNWidgets(2));
          expect(
            find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.browserAddProfile),
            findsOneWidget,
          );
        case 'browser.work':
          expect(find.text('사내 문서'), findsOneWidget);
          expect(find.text('개인 메일'), findsNothing);
        case 'browser.reset':
          expect(find.text(l.browserResetTitle('개인')), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  test('demo profile reset preserves other profiles and only disconnects on request', () async {
    final session = Scenario.find('browser.work')!.create();
    addTearDown(session.dispose);
    final api = session.api;
    for (final unlink in [false, true]) {
      await api.resetBrowserProfile('work', unlink: unlink);
      final profiles = await api.browserProfiles();
      expect(profiles.singleWhere((p) => p.name == '업무').logins, hasLength(unlink ? 0 : 2));
      expect(profiles.singleWhere((p) => p.name == '개인').logins, hasLength(1));
    }
  });
  test('demo scenario manifest', () {
    final ids = Scenario.all.map((s) => s.id).toList();
    expect(ids.toSet(), hasLength(ids.length));
    for (final scenario in Scenario.all) {
      expect(Scenario.find(scenario.id), same(scenario));
    }
  });
  test('scenario links whitelist flags and compose list states', () async {
    final s = Scenario.fromUri(
      Uri.parse('/?demo=env.default&flags=single,many,longNames,offline,files,bogus'),
    )!.create();
    addTearDown(s.dispose);
    final row = (await s.api.envs()).single;
    expect(row.state, 'disconnected');
    expect(row.displayName.length, greaterThan(70));
    expect(s.backend.flags, {DemoFlag.single, DemoFlag.longNames, DemoFlag.offline});
    expect(Scenario.fromUri(Uri(queryParameters: s.backend.parameters))!.flags, s.backend.flags);
    expect(Scenario.fromUri(Uri.parse('/?demo=unknown')), isNull);
  });
  test('one-shot errors, pending requests and chat share the gate', () async {
    final s = Scenario.find('env.default')!.create();
    addTearDown(s.dispose);
    final gate = s.backend.gate;
    gate.arm(NextResult.serverError);
    await s.api.unreadSchedules();
    await expectLater(
      s.api.deleteEnv('studio-1'),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 503)),
    );
    expect(await s.api.envs(), hasLength(3));
    gate.arm(NextResult.hold);
    final pending = s.api.deleteEnv('studio-1');
    await Future<void>.delayed(Duration.zero);
    expect(gate.waiting, isTrue);
    expect(await s.api.envs(), hasLength(3));
    gate.resume();
    await pending;
    expect(await s.api.envs(), hasLength(2));
    final socket = ChatConnection(s.config!);
    addTearDown(socket.close);
    socket.open('demo', requestId: 1);
    gate.arm(NextResult.forbidden);
    final event = socket.events.first;
    socket.send('Hello');
    expect(await event, isA<CoreError>());
    expect(gate.next, NextResult.normal);
  });
  test('interrupt replaces a running demo reply without queuing the new message', () async {
    final s = Scenario.find('chat.running')!.create();
    addTearDown(s.dispose);
    final socket = ChatConnection(s.config!);
    addTearDown(socket.close);
    socket.open('demo', requestId: 1);
    final events = expectLater(
      socket.events,
      emitsInOrder([
        isA<QueueAck>(),
        isA<TurnDone>().having((e) => e.stopped, 'stopped', true),
        isA<QueueApplied>().having((e) => e.item.text, 'text', 'next'),
        isA<AssistantStart>(),
      ]),
    );
    socket.queueAdd(const QueuedMessage('m', 'next', interrupt: true));
    await events;
  });

  test('seeded lists and preview bytes use the production decoders', () async {
    final s = Scenario.find('settings.notes')!.create();
    addTearDown(s.dispose);
    expect((await s.api.searchNotes(null, 'release', 0)).$1, hasLength(4));
    expect((await s.api.readNote('item-0', null)).revision, 1);
    expect(await s.api.mcpServers(), hasLength(4));
    expect(await s.api.secrets(), hasLength(4));
    expect((await s.api.schedules()).tasks, hasLength(4));
    expect(await s.api.skills(), hasLength(4));
    final timeline = await s.api.fileTimeline();
    expect(timeline.transfers, hasLength(4));
    final summary = await s.api.filePage(summary: true);
    expect(summary.transfers, isEmpty);
    expect(summary.count, timeline.count);
    const search = FileQuery(q: 'review', filters: 'image,received');
    final first = await s.api.filePage(search: search, limit: 1);
    expect(first.matches, 2);
    expect(first.nextCursor, isNotNull);
    final next = await s.api.filePage(search: search, cursor: first.nextCursor, limit: 1);
    expect(next.transfers.single.file.id, timeline.transfers[2].file.id);
    expect(next.nextCursor, isNull);
    final detail = await s.api.fileDetail(next.transfers.single.file.id);
    expect(detail.file.id, next.transfers.single.file.id);
    await s.api.deleteFile(timeline.transfers.first.file.id);
    expect((await s.api.fileTimeline()).count, 3);
    expect((await s.api.attachmentBytes('chart')).take(4), [137, 80, 78, 71]);
  });
  test('demo auth cannot persist or reconnect to a real address', () async {
    final session = Scenario.find('auth.login')!.create();
    addTearDown(session.dispose);
    expect(session.device.isEmpty, isTrue);
    await session.connect('https://example.org', () => true);
    await session.signedIn(
      await CoreApi(session.config!).login(email: 'demo@example.test', password: 'fake', deviceName: 'demo'),
    );
    expect(session.stage, AppStage.ready);
    expect(() => session.config!.ws('/ws'), throwsStateError);
    await expectLater(
      session.api.deleteMcp('missing'),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 501)),
    );
    await session.signOut();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('core.token'), 'live');
    expect(prefs.getString('developer.server'), 'live');
  });
  test('environment changes are scoped to one scenario', () async {
    final scenario = Scenario.find('env.empty')!;
    final session = scenario.create();
    final other = scenario.create();
    addTearDown(session.dispose);
    addTearDown(other.dispose);
    await session.api.createEnv(name: 'local');
    expect((await session.api.envs()).single.name, 'local');
    expect(await other.api.envs(), isEmpty);
    await session.api.deleteEnv('local');
    expect(await session.api.envs(), isEmpty);
  });
  test('approval remains pending until answered and resets with the scenario', () async {
    final session = Scenario.find('chat.approval')!.create();
    final socket = ChatConnection(session.config!);
    addTearDown(session.dispose);
    addTearDown(socket.close);
    await socket.connect();
    final opened = socket.events.first;
    socket.open('demo', requestId: 1);
    expect(((await opened as Opened).items.last as RequestItem).state, isA<RequestPending>());
    final events = socket.events.take(2).toList();
    socket.approve('review');
    expect(await events, [isA<RequestUpdated>(), isA<TurnDone>()]);
  });
  testWidgets('startup does not offer demo or accept a pre-login toggle', (tester) async {
    final live = _OfflineSession();
    final locale = LocaleController(await SharedPreferences.getInstance());
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(DemoHost(session: live, locale: locale));
    await tester.pumpAndSettle();
    expect(find.textContaining('demo', findRichText: true), findsNothing);
    live.developer = true;
    live.toggleDemo!();
    await tester.pumpAndSettle();
    expect(find.byType(DemoPanel), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('phone searches and reopens a named preset', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final prefs = await SharedPreferences.getInstance();
    final live = _OfflineSession();
    final locale = LocaleController(prefs);
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    final launcher = find.bySemanticsLabel('UI demo mode').first;
    late Offset moved;
    Future<void> start() async {
      await tester.pumpWidget(
        DemoHost.preview(key: UniqueKey(), session: live, locale: locale, initial: Scenario.all.first),
      );
      await tester.pumpAndSettle();
      expect(find.text('Exit demo'), findsNothing);
      final initial = tester.getCenter(launcher);
      await tester.drag(launcher, const Offset(-180, -120));
      await tester.pumpAndSettle();
      moved = tester.getCenter(launcher);
      expect(moved.dx, lessThan(initial.dx - 100));
      expect(moved.dy, lessThan(initial.dy - 60));
      expect(find.text('Exit demo'), findsNothing);
      await tester.tap(launcher);
      await tester.pumpAndSettle();
    }

    await start();
    await tester.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await tester.tap(f.first);
      await tester.pumpAndSettle();
    }

    expect(find.text('Exit demo'), findsOneWidget);
    await tester.enterText(
      find.descendant(of: find.byType(TRTextField).last, matching: find.byType(EditableText)),
      'env.empty',
    );
    await tester.pumpAndSettle();
    await tap(find.text('Environments · Empty'));
    expect(tester.widget<DemoPanel>(find.byType(DemoPanel)).scenario.id, 'env.empty');
    expect(tester.getCenter(launcher), moved);
    await tester.drag(launcher, const Offset(-1000, -1000));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(launcher).dx, greaterThanOrEqualTo(0));
    expect(tester.getTopLeft(launcher).dy, greaterThanOrEqualTo(0));
    await tap(launcher);
    await tap(find.bySemanticsLabel('Saved'));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Controls'), findsOneWidget);
    await tap(find.bySemanticsLabel('Saved'));
    await tap(find.text('Save current screen'));
    await tester.enterText(find.byType(EditableText).last, 'My empty list');
    await tester.pumpAndSettle();
    await tap(find.text('Save'));
    expect(find.text('My empty list'), findsOneWidget);
    await tap(find.text('Exit demo'));
    expect(live.config, isNull);
    await start();
    await tap(find.bySemanticsLabel('Saved'));
    await tap(find.text('My empty list'));
    expect(tester.widget<DemoPanel>(find.byType(DemoPanel)).scenario.id, 'env.empty');
    expect(prefs.getString('developer.server'), 'live');
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('controller switches routes, resets and returns to the original session', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final live = _OfflineSession();
    final locale = LocaleController(prefs);
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(DemoHost.preview(session: live, locale: locale, initial: Scenario.all.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final first = tester.widget<UnumApp>(find.byType(UnumApp)).session;
    await tester.tap(find.bySemanticsLabel('UI demo mode').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Envs').first);
    await tester.pumpAndSettle();
    final empty = find.text('Environments · Empty');
    await tester.ensureVisible(empty);
    await tester.pumpAndSettle();
    await tester.tap(empty);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<DemoPanel>(find.byType(DemoPanel)).scenario.id, 'env.empty');
    expect(tester.widget<UnumApp>(find.byType(UnumApp)).session, isNot(first));
    await tester.tap(find.bySemanticsLabel('UI demo mode').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exit demo'));
    await tester.pump();
    expect(tester.widget<UnumApp>(find.byType(UnumApp)).session, same(live));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('controls combine long names and offline rows without replacing live preferences', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final live = AppSession();
    final locale = LocaleController(prefs);
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      DemoHost.preview(session: live, locale: locale, initial: Scenario.find('env.default')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('UI demo mode').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Controls'));
    await tester.pumpAndSettle();
    for (final label in ['Long names', 'Disconnected']) {
      final control = find.text(label);
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      await tester.tap(control);
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.text('Apply'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(tester.widget<DemoPanel>(find.byType(DemoPanel)).scenario.flags, {
      DemoFlag.longNames,
      DemoFlag.offline,
    });
    expect(prefs.getString('core.token'), 'live');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
