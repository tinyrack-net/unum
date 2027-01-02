import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/home_shell.dart';
import 'package:unum_app/src/session.dart';

const project = '00000000-0000-0000-0000-000000000001';
const cursor = 'opaque +/=&#?';
Map<String, dynamic> row(String id) => {
  'id': id,
  'title': 'Chat $id',
  'created_at': 1,
  'updated_at': 2,
  if (id.startsWith('p')) 'project': project,
};

class _Session extends AppSession {
  _Session() : super.demo() {
    config = const CoreConfig(baseUrl: 'https://example.invalid', token: 'test');
  }
  final requests = <Uri>[];
  final global = ['g1', 'g2', 'g3'];
  final folder = ['p1', 'p2', 'p3', 'p4', 'p5'];
  int? pageError;
  int extraProjects = 0;
  bool paged = false;
  int concurrent = 0, peak = 0;
  Iterable<Uri> get scopedPages => requests.where((u) => u.queryParameters.containsKey('project'));
  Completer<void>? gate;
  @override
  late final api = CoreApi(
    config!,
    client: MockClient((request) async {
      final uri = request.url;
      requests.add(uri);
      http.Response reply(Object value, [int code = 200]) => http.Response(jsonEncode(value), code);
      switch (uri.path) {
        case '/api/projects/$project':
          return reply({'id': project, 'name': 'Workspace', 'env': 'box', 'path': '/tmp'});
        case '/api/projects':
          if (paged) {
            final first = uri.queryParameters['cursor'] == null;
            return reply({
              'items': [
                if (first)
                  {'id': 'a', 'name': 'A', 'env': 'box', 'path': '/a'}
                else
                  {'id': project, 'name': 'Workspace', 'env': 'box', 'path': '/tmp'},
              ],
              if (first) 'next_cursor': cursor,
            });
          }
          return reply({
            'items': [
              for (var i = 0; i < extraProjects; i++)
                {'id': 'other$i', 'name': 'Other $i', 'env': 'box', 'path': '/tmp'},
              {'id': project, 'name': 'Workspace', 'env': 'box', 'path': '/tmp'},
            ],
          });
        case '/api/envs':
          return reply([]);
        case '/api/schedules/unread':
          return reply(0);
        case '/api/projects/$project/conversation-count':
          expect(request.method, 'GET');
          return reply(folder.length);
        case '/api/conversations/page':
          if (pageError != null) return reply({}, pageError!);
          final params = uri.queryParameters;
          expect(params['limit'], '50');
          if (params['project'] != null && params['project'] != project) {
            concurrent++;
            if (concurrent > peak) peak = concurrent;
            await Future<void>.delayed(Duration.zero);
            concurrent--;
            return reply({'items': []});
          }
          final ids = params['project'] == project ? folder : global;
          final offset = switch (params['cursor']) {
            null => 0,
            cursor => 2,
            'last' => 4,
            _ => fail('cursor: $uri'),
          };
          if (offset > 0) await gate?.future;
          return reply({
            'items': ids.skip(offset).take(2).map(row).toList(),
            'next_cursor': offset + 2 >= ids.length
                ? null
                : offset == 0
                ? cursor
                : 'last',
          });
        default:
          final id = uri.pathSegments[2];
          if (uri.path.endsWith('/summary')) {
            return [...global, ...folder].contains(id) ? reply(row(id)) : reply({}, 404);
          }
          if (uri.path.endsWith('/archive') || request.method == 'DELETE') {
            folder.remove(id);
            return reply({});
          }
          fail('Unexpected request: $uri');
      }
    }),
  );
  Iterable<String> ids(String? scope) => conversations!.where((c) => c.project == scope).map((c) => c.id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Session s;
  setUp(() => s = _Session());
  test('sidebar only reads one project page, resolves a deep link and merges its eventual page', () async {
    s.paged = true;
    await s.refreshConversations();
    expect(s.projects!.single.id, 'a');
    expect(s.hasMoreProjects, isTrue);
    await s.ensureProject(project);
    expect(s.project(project)?.name, 'Workspace');
    expect(s.requests.where((u) => u.path == '/api/projects'), hasLength(1));
    await Future.wait([s.loadMoreProjects(), s.loadMoreProjects()]);
    expect(s.requests.where((u) => u.path == '/api/projects'), hasLength(2));
    expect(s.projects!.map((p) => p.id), ['a', project]);
    expect(s.hasMoreProjects, isFalse);
    await s.refreshConversations();
    expect(s.projects!.map((p) => p.id), ['a', project]);
  });

  tearDown(() => s.dispose());
  test('resource sync replays only loaded windows and retains their depth', () async {
    final reload = s.activity.resources.reload!;
    expect(await reload(true, true, () => true), isTrue);
    expect(s.ids(null), ['g1', 'g2']);
    expect(s.scopedPages, isEmpty);
    await s.expandProject(project);
    await s.loadMoreConversations(project);
    s.requests.clear();
    s.folder.insert(0, 'p0');
    expect(await reload(false, true, () => true), isTrue);
    expect(s.ids(project), ['p0', 'p1', 'p2', 'p3']);
    expect(s.scopedPages, hasLength(2));
    expect(s.requests.any((uri) => uri.path == '/api/conversations' || uri.path == '/api/projects'), isFalse);
  });
  test('only expanded projects refresh, with bounded concurrent reads', () async {
    s.extraProjects = 40;
    await s.refreshConversations();
    expect(s.scopedPages, isEmpty);
    for (var i = 0; i < 12; i++) {
      await s.expandProject('other$i');
    }
    s.collapseProject('other2');
    s.requests.clear();
    await Future.wait(List.generate(10, (_) => s.refreshConversations()));
    expect(s.peak, inInclusiveRange(2, 4));
    expect(s.scopedPages.map((u) => u.queryParameters['project']), isNot(contains('other2')));
    expect(s.scopedPages, hasLength(11));
  });
  test('fresh delete count does not load or expand a folded list', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    s.collapseProject(project);
    s.folder.add('p6');
    s.requests.clear();
    expect(await s.freshProjectCount(project), 6);
    expect(s.requests.single.path, '/api/projects/$project/conversation-count');
    await s.refreshConversations();
    expect(s.scopedPages, isEmpty);
    expect(s.ids(project), isEmpty);
  });
  test('refresh checks only the open link, not unread chats or past links', () async {
    s.folder.addAll(List.generate(40, (i) => 'px$i'));
    await s.refreshConversations();
    s.openSidebarChat = 'p1';
    for (final id in s.folder) {
      expect(await s.ensureConversation(id), isTrue);
      expect(s.ids(project), contains(id));
    }
    s.activity.seed([for (final id in s.folder) ConversationActivity(id: id, resultSeq: 1)]);
    s.requests.clear();
    await s.refreshConversations();
    expect(s.scopedPages, isEmpty);
    expect(s.requests.where((u) => u.path.endsWith('/summary')).single.path, '/api/conversations/p1/summary');
    expect(s.ids(project), ['p1']);
    expect(s.folder.any(s.conversationRemoved), isFalse);
    s.folder.remove('p1');
    await s.refreshConversations();
    expect(s.conversationRemoved('p1'), isTrue);
  });
  test('collapse preserves active chat, re-expansion merges it in server order', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    await s.loadMoreConversations(project);
    s.openSidebarChat = 'p4';
    s.collapseProject(project);
    expect(s.ids(project), ['p4']);
    await s.expandProject(project);
    expect(s.ids(project), ['p1', 'p2', 'p3', 'p4']);
    await s.loadMoreConversations(project);
    expect(s.ids(project), s.folder);
  });
  test('reopen seeds all cached pages while fresh cursors replay atomically', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    await s.loadMoreConversations(project);
    s.collapseProject(project);
    s.folder.insert(0, 'p0');
    s.requests.clear();
    s.gate = Completer();
    final pending = s.expandProject(project);
    expect(s.ids(project), ['p1', 'p2', 'p3', 'p4']);
    expect(s.hasMoreConversations(project), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(s.scopedPages.map((u) => u.queryParameters['cursor']), [null, cursor]);
    expect(s.ids(project), ['p1', 'p2', 'p3', 'p4']);
    s.gate!.complete();
    await pending;
    expect(s.ids(project), ['p0', 'p1', 'p2', 'p3']);
    expect(s.conversationRemoved('p4'), isFalse);
    await s.loadMoreConversations(project);
    expect(s.ids(project), s.folder);
  });
  test('replay failure keeps cached rows and cursor but not local archives', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    s.collapseProject(project);
    await s.archiveConversation('p1');
    s.pageError = 503;
    await s.expandProject(project);
    expect(s.ids(project), ['p2']);
    expect(s.hasMoreConversations(project), isTrue);
    expect(s.loadingMoreConversations(project), isFalse);
    expect(s.conversationRemoved('p1'), isTrue);
  });
  test('least recently folded folders are evicted within the page budget', () async {
    s.extraProjects = 32;
    await s.refreshConversations();
    await s.expandProject(project);
    await s.loadMoreConversations(project);
    s.collapseProject(project);
    for (var i = 0; i < 31; i++) {
      await s.expandProject('other$i');
      s.collapseProject('other$i');
    }
    final cold = s.expandProject(project);
    expect(s.ids(project), isEmpty);
    await cold;
    expect(s.ids(project), ['p1', 'p2']);
  });
  test('idle heartbeat revalidates reopened depth but never fetches folded scopes', () async {
    final sync = s.activity.resources;
    final reload = sync.reload!;
    Future<void> frame(int version) async {
      final applied = Completer<bool>();
      sync.reload = (p, c, current) async {
        final result = await reload(p, c, current);
        applied.complete(result);
        return result;
      };
      s.activity.accept({
        'type': version == 0 ? 'snapshot' : 'heartbeat',
        'activities': <dynamic>[],
        'resources': {'instance_id': 'a', 'projects': 0, 'conversations': version},
      });
      expect(await applied.future.timeout(const Duration(seconds: 3)), isTrue);
      await Future<void>.value();
      expect(sync.caughtUp, isTrue);
    }

    await frame(0);
    await s.expandProject(project);
    await s.loadMoreConversations(project);
    s.collapseProject(project);
    s.requests.clear();
    s.folder.insert(0, 'p0');
    await frame(1);
    expect(s.scopedPages, isEmpty);
    await s.expandProject(project);
    expect(s.ids(project), ['p0', 'p1', 'p2', 'p3']);
    s.folder.remove('p2');
    await frame(2);
    expect(s.ids(project), ['p0', 'p1', 'p3', 'p4']);
    expect(s.scopedPages, hasLength(4));
  });
  test('rapid re-expansion ignores an old in-flight load more', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    s.gate = Completer();
    final pending = s.loadMoreConversations(project);
    s.collapseProject(project);
    await s.expandProject(project);
    s.gate!.complete();
    await pending;
    expect(s.ids(project), ['p1', 'p2']);
    expect(s.hasMoreConversations(project), isTrue);
  });
  test('refresh replays loaded depth without mistaking displaced rows for removals', () async {
    await s.refreshConversations();
    expect(s.requests[1].queryParameters, {'limit': '50'});
    expect(s.ids(null), ['g1', 'g2']);
    expect(s.ids(project), isEmpty);
    await s.expandProject(project);
    expect(s.ids(project), ['p1', 'p2']);
    s.gate = Completer();
    final pending = s.loadMoreConversations(project);
    await s.loadMoreConversations(project);
    s.gate!.complete();
    await pending;
    expect(s.requests.where((u) => u.queryParameters.containsKey('cursor')), hasLength(1));
    expect(s.ids(project), ['p1', 'p2', 'p3', 'p4']);
    s.folder.insert(0, 'p0');
    await s.refreshConversations();
    expect(s.ids(project), ['p0', 'p1', 'p2', 'p3']);
    expect(s.requests.where((u) => u.path.endsWith('/summary')), isEmpty);
    expect(s.conversationRemoved('p4'), isFalse);
    s.openSidebarChat = 'p2';
    s.folder.remove('p2');
    await s.refreshConversations();
    expect(s.conversationRemoved('p2'), isTrue);
    expect(s.ids(null), ['g1', 'g2']);
    await s.archiveConversation('p1');
    expect(s.ids(project), ['p0', 'p3', 'p4']);
    expect(s.requests.where((u) => u.path.endsWith('/conversation-count')), isEmpty);
  });
  test('off-page file/deep link resolves without loading intermediate pages and deduplicates', () async {
    await s.refreshConversations();
    expect(await s.ensureConversation('p5'), isTrue);
    s.openSidebarChat = 'p5';
    expect(s.ids(project), ['p5']);
    await s.expandProject(project);
    expect(await s.ensureConversation('scheduled'), isFalse);
    expect(s.conversationRemoved('scheduled'), isFalse);
    expect(s.ids(project), ['p1', 'p2', 'p5']);
    await s.refreshConversations();
    expect(s.ids(project), ['p1', 'p2', 'p5']);
    await s.loadMoreConversations(project);
    await s.loadMoreConversations(project);
    expect(s.ids(project), s.folder);
    expect(s.ids(project), hasLength(5));
    expect(s.hasMoreConversations(project), isFalse);
    expect(s.hasMoreConversations(null), isTrue);
  });
  test('delete invalidates in-flight load more without changing the other scope', () async {
    await s.refreshConversations();
    await s.expandProject(project);
    s.gate = Completer();
    final pending = s.loadMoreConversations(project);
    await s.deleteConversation('p1');
    s.gate!.complete();
    await pending;
    expect(s.conversationRemoved('p1'), isTrue);
    expect(s.ids(project), ['p2']);
    expect(s.loadingMoreConversations(project), isFalse);
    s.addConversation(ConversationSummary.fromJson(row('p0')));
    expect(s.ids(project), ['p0', 'p2']);
    expect(s.ids(null), ['g1', 'g2']);
  });
  test('a missing page never downgrades counts or direct links', () async {
    s.pageError = 404;
    await s.refreshConversations();
    s.folder.add('p6');
    expect(await s.freshProjectCount(project), 6);
    expect(s.requests.last.path, '/api/projects/$project/conversation-count');
    expect(await s.ensureConversation('p6'), isTrue);
    expect(await s.ensureConversation('archived'), isFalse);
    expect(s.requests.where((u) => u.path.endsWith('/summary')), hasLength(2));
  });
  for (final status in [403, 404]) {
    test('page $status keeps the last good window and never fetches all scopes', () async {
      await s.refreshConversations();
      final rows = s.conversations;
      s.pageError = status;
      await s.refreshConversations();
      expect(s.conversationError, isNotNull);
      expect(s.conversations, same(rows));
      expect(s.hasMoreConversations(null), isTrue);
      expect(s.requests.where((u) => u.path == '/api/conversations'), isEmpty);
    });
  }
  for (final mobile in [false, true]) {
    testWidgets('cold sidebar shows project spinner without loading chats (mobile: $mobile)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 900);
      addTearDown(t.view.reset);
      await s.refreshConversations();
      final running = ConversationActivity.fromJson({
        'id': 'p5',
        'project': project,
        'state': 'running',
        'result_seq': 0,
        'read_seq': 0,
        'revision': 1,
      });
      s.activity.seed([running]);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: HomeShell(session: s, location: '/c/g1', child: const SizedBox()),
        ),
      );
      if (mobile) t.widget<TRAppShell>(find.byType(TRAppShell)).controller!.openMobileNavigation();
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      final folder = find.ancestor(of: find.text('Workspace'), matching: find.byType(TRNavigationRow));
      final spinner = find.descendant(of: folder, matching: find.byType(TRSpinner));
      expect(spinner, findsOneWidget);
      expect(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRSpinner)), findsNothing);
      s.activity.seed([running.withPhase(TurnPhase.executing)]);
      await t.pump();
      expect(spinner, findsOneWidget);
      s.activity.seed([]);
      await t.pump();
      expect(spinner, findsNothing);
      expect(s.scopedPages, isEmpty);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('unmapped activity has a sidebar fallback and a deep link expands its project', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 900);
    addTearDown(t.view.reset);
    await s.refreshConversations();
    await s.ensureConversation('p5');
    s.activity.seed([const ConversationActivity(id: 'unknown', state: 'waiting')]);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: HomeShell(session: s, location: '/c/p5', child: const SizedBox()),
      ),
    );
    await t.pumpAndSettle();
    expect(s.scopedPages, hasLength(1));
    expect(find.text('Chat p1'), findsOneWidget);
    expect(find.text('Chat p5'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(TRNavigationGroup),
        matching: find.byWidgetPredicate((w) => w is TRTooltip && w.message == 'Waiting for your response'),
      ),
      findsOneWidget,
    );
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('sidebar load more actions are scoped to their own group', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 900);
    addTearDown(t.view.reset);
    s.activity.seed([const ConversationActivity(id: 'p5', state: 'waiting')]);
    await s.refreshConversations();
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: HomeShell(session: s, location: '/', child: const SizedBox()),
      ),
    );
    await t.pumpAndSettle();
    expect(s.scopedPages, isEmpty);
    expect(
      find.byWidgetPredicate((w) => w is TRTooltip && w.message == 'Waiting for your response'),
      findsOneWidget,
    );
    await t.tap(find.text('Workspace'));
    await t.pumpAndSettle();
    expect(find.text('Load more'), findsNWidgets(2));
    await t.tap(find.text('Load more').first);
    await t.pumpAndSettle();
    expect(find.text('Chat p3'), findsOneWidget);
    expect(find.text('Chat g3'), findsNothing);
    await t.tap(find.text('Workspace'));
    await t.pumpAndSettle();
    expect(find.text('Chat p3'), findsNothing);
    s.gate = Completer();
    await t.tap(find.text('Workspace'));
    await t.pump();
    expect(find.text('Chat p3'), findsOneWidget);
    s.gate!.complete();
    await t.pumpAndSettle();
    await t.tap(find.text('Load more').last);
    await t.pumpAndSettle();
    expect(find.text('Chat g3'), findsOneWidget);
    expect(find.text('Load more'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
