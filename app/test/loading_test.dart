import 'package:unum_app/src/pages/settings_page.dart' show SettingsCategory;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/loading.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/pages/agent_permissions.dart';
import 'package:unum_app/src/pages/permission_editor.dart';
import 'package:unum_app/src/pages/data_page.dart';
import 'package:unum_app/src/pages/files_page.dart';
import 'package:unum_app/src/pages/notes_page.dart';
import 'package:unum_app/src/pages/home_shell.dart';
import 'package:unum_app/src/pages/project_dialog.dart';
import 'package:unum_app/src/pages/schedules_page.dart';
import 'package:unum_app/src/pages/skills_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/connect/mobile_push.dart';
import 'package:unum_app/src/queries.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

class _Session extends ChangeNotifier implements AppSession {
  @override
  final linkNotifications = ValueNotifier<MobilePush?>(null);
  @override
  String? openSidebarChat;
  @override
  final activity = ActivityStore();
  @override
  bool get isDemo => false;
  @override
  String get preferenceScope => 'test-account';
  @override
  final settingsExits = SettingsExits();
  @override
  final _Api api = _Api();
  @override
  List<Project> get projects => [];
  @override
  bool get hasMoreProjects => false;
  final creations = <Completer<Project>>[];
  @override
  Future<Project> createProject({
    required String name,
    required String env,
    required String path,
    bool createFolder = false,
  }) {
    creations.add(Completer<Project>());
    return creations.last.future;
  }

  @override
  late final queries = SessionQueries(api);
  @override
  Future<List<EnvInfo>> fetchEnvironments() => queries.fetch(Queries.envs);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  @override
  CoreConfig get config => const CoreConfig(baseUrl: 'test');
  @override
  Future<int> unreadSchedules() async => 0;

  final archive = Completer<ArchiveList>();
  final tasks = Completer<ScheduleIndex>();
  @override
  Future<ArchiveList> archiveList({String query = '', String? cursor}) => archive.future;
  @override
  Future<ScheduleIndex> schedules({String? id, String? q, String? state, String? cursor}) => tasks.future;

  final files = <Completer<FileTimeline>>[];
  bool failSearch = false;
  final projectsPending = <Completer<List<Project>>>[];
  @override
  Future<List<Project>> projects() {
    projectsPending.add(Completer<List<Project>>());
    return projectsPending.last.future;
  }

  final notesAccess = Completer<String>();
  @override
  Future<String> noteAccess() => notesAccess.future;
  @override
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async {
    searches.add(query);
    if (failSearch) throw const ApiException(500, 'Search unavailable');
    return (<Note>[], false);
  }

  final rows = Completer<List<SkillSummary>>();
  int accessReads = 0;
  @override
  Future<String> skillAccess() async {
    if (++accessReads == 1) throw const ApiException(503, 'Offline');
    return 'read';
  }

  @override
  Future<ToolPolicy> policy() async => ToolPolicy(mode: 'ask', rules: {'skill:*': 'deny'});

  final environments = <Completer<List<EnvInfo>>>[];
  final folders = Completer<List<String>>();
  final offsets = <int>[];
  final cursors = <String?>[];
  bool incremental = false;
  final searches = <String>[];
  @override
  Future<({List<String> paths, String? cursor, bool truncated})> searchDirs(
    String env,
    String query,
    bool hidden,
    String? cursor,
  ) async {
    searches.add(query);
    cursors.add(cursor);
    if (incremental && cursor == null) {
      return (paths: <String>[], cursor: 'continue', truncated: false);
    }
    return (paths: ['/work/docs-old', '/work/docs'], cursor: null, truncated: false);
  }

  @override
  Future<List<EnvInfo>> envs() {
    environments.add(Completer<List<EnvInfo>>());
    return environments.last.future;
  }

  @override
  Future<({List<String> names, int total})> envDirPage(
    String env,
    String path, {
    required int offset,
    required int limit,
    required bool hidden,
  }) async {
    offsets.add(offset);
    final names = (await folders.future).where((n) => hidden || !n.startsWith('.')).toList();
    return (names: names.skip(offset).take(limit).toList(), total: names.length);
  }

  @override
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) {
    expect(summary, isTrue);
    return fileTimeline();
  }

  @override
  Future<FileTimeline> fileTimeline() {
    files.add(Completer<FileTimeline>());
    return files.last.future;
  }

  @override
  Future<List<SkillSummary>> skills() => rows.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(Widget child, {bool reduceMotion = false}) => MaterialApp(
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
      child: Scaffold(body: child),
    ),
  ),
);

void main() {
  for (final page in ['notes', 'schedules', 'files', 'archive']) {
    testWidgets('$page keeps its settings select in place while loading', (tester) async {
      final session = _Session();
      final api = session.api;
      final view = switch (page) {
        'notes' => NotesPage(session: session),
        'schedules' => SchedulesPage(session: session),
        _ => DataSettings(session: session, category: SettingsCategory.parse(page)!),
      };
      await tester.pumpWidget(_app(view));
      final form = find.byType(TRSettingsForm);
      TRSelect<Object> select() =>
          tester.widget<TRSettingsForm>(form).children.whereType<TRSelect<Object>>().single;
      final pending = select();
      final bounds = tester.getRect(form);
      expect(pending.loadingLabel, tester.element(form).l10n.demoLoading);
      expect(pending.enabled, isFalse);
      expect(pending.value, isNull);
      expect(pending.items, isEmpty);
      switch (page) {
        case 'notes':
          api.notesAccess.complete('read');
        case 'schedules':
          api.tasks.complete(
            ScheduleIndex.fromJson({
              'settings': {'enabled': true, 'access': 'read'},
              'tasks': [],
            }),
          );
        case 'files':
          api.files.single.complete(FileTimeline(90, 0, 0, []));
        case 'archive':
          api.archive.complete(ArchiveList.fromJson({'days': 90, 'conversations': []}));
      }
      await tester.pumpAndSettle();
      final loaded = select();
      expect(loaded.enabled, isTrue);
      expect(loaded.value, page == 'notes' || page == 'schedules' ? 'read' : 90);
      expect(loaded.label, pending.label);
      expect(loaded.helperText, pending.helperText);
      expect(tester.getRect(form), bounds);
    });
  }

  for (final size in [TRUiSize.lg, TRUiSize.xl]) {
    testWidgets('Loading menu and adjacent switch retain their positions at $size', (tester) async {
      Widget view(Widget action) => _app(
        TRUiDensityScope(
          controlSize: size,
          child: TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                label: const Text('Environment'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: TRSpacing.small,
                  children: [const TRSwitch(), action],
                ),
              ),
            ],
          ),
        ),
        reduceMotion: true,
      );
      await tester.pumpWidget(view(loadingMenu));
      final slot = tester.getRect(find.byWidget(loadingMenu));
      final toggle = tester.getRect(find.byType(TRSwitch));
      await tester.pumpWidget(
        view(
          const TRMenu.icon(icon: Icon(LucideIcons.ellipsis), label: 'Options', menuChildren: [Text('Edit')]),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TRMenu)), slot);
      expect(tester.getRect(find.byType(TRSwitch)), toggle);
    });
  }
  testWidgets('phone chat and settings keep system bars outside the routed content', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.padding = const FakeViewPadding(top: 46, bottom: 24);
    addTearDown(tester.view.reset);
    final session = _Session();
    for (final path in ['/', '/settings']) {
      const key = Key('routed-content');
      await tester.pumpWidget(
        _app(
          HomeShell(
            session: session,
            location: path,
            child: path == '/'
                ? const ChatBootLoading(key: key, conversation: false)
                : const SizedBox.expand(key: key),
          ),
          reduceMotion: true,
        ),
      );
      expect(tester.getRect(find.byKey(key)), const Rect.fromLTRB(0, 46, 390, 820));
      if (path == '/') {
        expect(tester.getTopLeft(find.byType(TRPaneHeader)).dy, 46);
        expect(tester.getBottomRight(find.byType(LoadingField)).dy, lessThan(820));
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final notes in [true, false]) {
    testWidgets('${notes ? "Notes" : "Files"} stops loading on error and retries', (tester) async {
      final session = _Session();
      final api = session.api;
      await tester.pumpWidget(
        _app(
          notes ? NotesPage(session: session, viewer: true) : FilesSettings(session: session, viewer: true),
        ),
      );
      const error = ApiException(500, 'Offline');
      if (notes) {
        api.projectsPending.single.completeError(error);
      } else {
        api.files.single.completeError(error);
      }
      await tester.pumpAndSettle();
      expect(find.byType(TRSkeleton), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      if (notes) {
        api.projectsPending.last.complete([]);
      } else {
        api.files.last.complete(FileTimeline(0, 0, 0, []));
      }
      await tester.pumpAndSettle();
      expect(find.text(notes ? 'No saved notes.' : 'No files exchanged yet.'), findsOneWidget);
      if (notes) {
        await tester.tap(find.byIcon(LucideIcons.search));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), '  meeting  ');
        await tester.pump(const Duration(milliseconds: 310));
        await tester.pumpAndSettle();
        expect(api.searches.last, 'meeting');
        await tester.tap(find.text('No notes found.'));
        await tester.pump(const Duration(milliseconds: 310));
        await tester.pumpAndSettle();
        expect(api.searches.last, '');
      }
    });
  }

  testWidgets('note search offers a safe retry after permissions have loaded', (tester) async {
    final session = _Session();
    final api = session.api..failSearch = true;
    await tester.pumpWidget(_app(NotesPage(session: session, viewer: true)));
    api.projectsPending.single.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('Search unavailable'), findsOneWidget);
    expect(find.byType(TRSkeleton), findsNothing);
    api.failSearch = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(api.searches, ['', '']);
    expect(api.projectsPending, hasLength(1));
    expect(find.text('No saved notes.'), findsOneWidget);
  });
  testWidgets('pending files reserve gallery squares; refresh keeps data until empty response', (
    tester,
  ) async {
    final session = _Session();
    await tester.pumpWidget(_app(FilesSettings(session: session, viewer: true)));
    expect(find.byType(TRSpinner), findsNothing);
    expect(find.bySemanticsLabel('Loading page'), findsOneWidget);
    final squares = find.descendant(of: find.byType(LoadingRegion), matching: find.byType(AspectRatio));
    final bounds = tester.getRect(squares.first);
    final next = tester.getRect(squares.at(1));
    expect(bounds.height, bounds.width);
    expect(next.left, greaterThan(bounds.right));
    FileTimeline timeline(List<String> names) => FileTimeline(0, names.length, names.length, [
      for (final name in names)
        FileTransfer.fromJson({
          'file': {'name': name, 'id': name, 'mime': 'text/plain', 'size': 1},
          'sent_at': 100,
          'received': true,
          'conversation': 'c',
          'title': 'demo',
          'kept': false,
        }),
    ]);
    session.api.files.single.complete(timeline(['demo.txt', 'second.txt']));
    await tester.pumpAndSettle();
    expect(find.byType(TRSkeleton), findsNothing);
    final previews = find.byType(FileThumbnail);
    expect(tester.getRect(previews.first), bounds);
    expect(tester.getRect(previews.at(1)), next);
    // A route remount must show cached rows before the new request settles.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_app(FilesSettings(session: session, viewer: true)));
    expect(find.text('demo.txt'), findsOneWidget);
    expect(find.byType(TRSkeleton), findsNothing);
    expect(session.api.files, hasLength(2));
    session.api.files.last.complete(timeline(['demo.txt']));
    await tester.pumpAndSettle();
    session.activity.accept({
      'type': 'snapshot',
      'activities': [],
      'resources': {
        'instance_id': 'fixture',
        'projects': 0,
        'conversations': 0,
        'collections': {'files': 1},
      },
    });
    await tester.pump(const Duration(milliseconds: 200));
    expect(session.api.files, hasLength(3));
    expect(find.text('demo.txt'), findsOneWidget);
    expect(find.byType(TRSkeleton), findsNothing);
    session.api.files.last.complete(timeline([]));
    await tester.pumpAndSettle();
    expect(find.text('No files exchanged yet.'), findsOneWidget);
  });

  testWidgets('global skill permissions retry a failed access read', (t) async {
    final session = _Session();
    session.api.rows.complete([]);
    await t.pumpWidget(_app(PermissionPage(session: session, scope: PermissionScope.skills)));
    await t.pumpAndSettle();
    expect(find.text('Could not load permissions'), findsOneWidget);
    expect(find.byType(TRSelect<String>), findsNothing);
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(session.api.accessReads, 2);
    expect(find.text('Could not load permissions'), findsNothing);
    expect(t.widget<TRSelect<String>>(find.byKey(const ValueKey('skill:*'))).value, 'deny');
  });

  testWidgets('loaded skills list has no permissions shortcut', (t) async {
    final session = _Session();
    session.api.rows.complete([
      SkillSummary.fromJson({
        'id': 'example',
        'name': 'example',
        'description': 'Test',
        'source': 'user',
        'enabled': true,
        'files': [],
        'updated_at': 0,
      }),
      SkillSummary.fromJson({
        'id': 'builtin',
        'name': 'files',
        'description': 'System skill',
        'source': 'system',
        'enabled': true,
        'files': [],
        'updated_at': 0,
      }),
    ]);
    await t.pumpWidget(_app(SkillsSettings(session: session)));
    await t.pumpAndSettle();
    expect(find.text('example'), findsOneWidget);
    TRSwitch toggle(String name) => t.widget<TRSwitch>(
      find.descendant(of: find.widgetWithText(TRNavigationRow, name), matching: find.byType(TRSwitch)),
    );
    expect(toggle('example').disabled, isFalse);
    expect(toggle('files').checked, isTrue);
    expect(toggle('files').disabled, isTrue);
    expect(toggle('files').onCheckedChange, isNull);
    expect(find.text('Skill permissions'), findsNothing);
    expect(session.api.accessReads, 0);
  });

  testWidgets('skills list omits permissions while loading and after failure', (tester) async {
    final session = _Session();
    await tester.pumpWidget(_app(SkillsSettings(session: session)));
    expect(find.text('Skill permissions'), findsNothing);
    expect(find.byType(LoadingRegion), findsOneWidget);
    session.api.rows.completeError(const ApiException(500, 'Load failed'));
    await tester.pumpAndSettle();
    expect(find.byType(TRSkeleton), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(TRSwitch), findsNothing);
    expect(find.text('Skill permissions'), findsNothing);
  });

  testWidgets('project picker jumps to a distant page and waits for demand on empty search slices', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final session = _Session();
    final api = session.api..incremental = true;
    await t.pumpWidget(_app(NewProjectDialog(session: session)));
    api.environments.single.complete([
      EnvInfo.fromJson({'name': 'pc', 'state': 'connected'}),
    ]);
    api.folders.complete(List.generate(6400, (i) => 'folder-$i'));
    await t.pumpAndSettle();
    expect(api.offsets, [0]);
    final list = t.widget<CustomScrollView>(find.byType(CustomScrollView));
    final position = list.controller!.position;
    final end = position.maxScrollExtent;
    position.jumpTo(end);
    await t.pumpAndSettle();
    expect(api.offsets, [0, 6336]);
    expect(position.maxScrollExtent, closeTo(end, .01));
    expect(find.text('folder-6399'), findsOneWidget);
    await t.enterText(find.byType(EditableText), 'docs');
    await t.pump(const Duration(milliseconds: 260));
    await t.pumpAndSettle();
    expect(api.cursors, [null]);
    await t.tap(find.text('Load more'));
    await t.pumpAndSettle();
    expect(api.cursors, [null, 'continue']);
    expect(find.text('docs-old', findRichText: true), findsOneWidget);
  });

  for (final width in [390.0, 800.0]) {
    testWidgets('project picker offers connection help, then opens the online home at $width', (t) async {
      SharedPreferences.setMockInitialValues({'picker.test-account': 'offline'});
      await t.binding.setSurfaceSize(Size(width, 720));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final session = _Session();
      await t.pumpWidget(_app(NewProjectDialog(session: session)));
      session.api.environments.single.complete([]);
      await t.pumpAndSettle();
      expect(find.textContaining('standalone envd'), findsOneWidget);
      expect(find.text('Environments'), findsOneWidget);
      expect(find.text('Open this folder'), findsNothing);
      await t.tap(find.text('Retry'));
      await t.pump();
      final offline = EnvInfo.fromJson({'name': 'offline', 'state': 'disconnected'});
      session.api.environments.last.complete([offline]);
      await t.pumpAndSettle();
      expect(find.textContaining('No computers are online'), findsOneWidget);
      await t.tap(find.text('Retry'));
      await t.pump();
      session.api.environments.last.complete([
        offline,
        EnvInfo.fromJson({'name': 'studio', 'state': 'connected', 'home': '/home/alex'}),
      ]);
      session.api.folders.complete(['docs']);
      await t.pumpAndSettle();
      expect(find.text('/home/alex'), findsOneWidget);
      expect(find.text('docs'), findsOneWidget);
    });

    testWidgets('project picker keeps actions fixed through loading, retry and inline creation at $width', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(Size(width, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final session = _Session();
      await tester.pumpWidget(_app(NewProjectDialog(session: session)));
      final top = tester.getTopLeft(find.text('Add project'));
      final bottom = tester.getCenter(find.text('Open this folder')).dy;
      expect(find.byType(LoadingRows), findsOneWidget);
      session.api.environments.single.completeError(const ApiException(500, 'Offline'));
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.text('Open this folder')).dy, bottom);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      session.api.environments.last.complete([
        EnvInfo.fromJson({'name': 'example', 'state': 'connected', 'create_dir': true}),
      ]);
      await tester.pump();
      await tester.pump();
      expect(find.byType(LoadingRows), findsOneWidget);
      final rows = find.byType(TRNavigationRow);
      double gap() => tester.getRect(rows.at(1)).top - tester.getRect(rows.first).bottom;
      final pendingGap = gap();
      expect(pendingGap, greaterThan(0));
      session.api.folders.complete(['docs', 'src', '.hidden']);
      await tester.pumpAndSettle();
      expect(find.text('docs'), findsOneWidget);
      expect(gap(), closeTo(pendingGap, .01));
      expect(find.text('.hidden'), findsNothing);
      expect(tester.getCenter(find.text('Open this folder')).dy, bottom);
      // Check the composed picker as well as the shared component metrics.
      final folders = find.byIcon(LucideIcons.folder);
      expect(folders, findsNWidgets(2));
      final axis = tester.getCenter(folders.first).dx;
      expect(tester.getCenter(folders.last).dx, axis);
      for (final icon in [LucideIcons.folderOpen, LucideIcons.arrowLeft, LucideIcons.search]) {
        expect(tester.getCenter(find.byIcon(icon)).dx, axis);
      }
      expect(tester.getTopLeft(find.text('docs')).dx, tester.getTopLeft(find.text('/').last).dx);
      final input = find.descendant(
        of: find.byKey(const ValueKey('folder-search')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(input, 'do');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(input, 'docs');
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pumpAndSettle();
      expect(session.api.searches, ['docs']);
      expect(
        tester.getTopLeft(find.text('docs', findRichText: true).last).dy,
        lessThan(tester.getTopLeft(find.text('docs-old', findRichText: true)).dy),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('docs-old', findRichText: true), findsNothing);
      await tester.tap(find.bySemanticsLabel('New folder').first);
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.text('Create and open')).dy, bottom);
      expect(tester.getTopLeft(find.text('Add project')), top);
    });
  }

  testWidgets('project picker confirms dirty Escape and back, and blocks both during a single save', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final session = _Session();
    await tester.pumpWidget(_app(const Text('Launch')));
    final result = showTREditor<Project>(
      context: tester.element(find.text('Launch')),
      builder: (_) => NewProjectDialog(session: session),
    );
    await tester.pump();
    session.api.environments.single.complete([
      EnvInfo.fromJson({'name': 'example', 'state': 'connected', 'create_dir': true}),
    ]);
    session.api.folders.complete([]);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('New folder').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).last, 'draft');
    await tester.pumpAndSettle();

    Future<void> escape() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    }

    Future<void> back() async {
      await tester.binding.handlePopRoute();
    }

    for (final dismiss in [escape, back]) {
      await dismiss();
      await tester.pumpAndSettle();
      expect(find.text('Discard changes?'), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
      await tester.pumpAndSettle();
      expect(find.text('draft'), findsOneWidget);
    }

    // Invoke the same callback twice before the disabled button rebuilds.
    await tester.tap(find.byType(EditableText).last);
    await tester.pump();
    final submit = tester.widget<TRButton>(find.widgetWithText(TRButton, 'Create and open')).onPressed!;
    submit();
    submit();
    expect(session.creations, hasLength(1));
    await tester.pump();
    await escape();
    await tester.pump();
    await back();
    await tester.pump();
    expect(find.text('Discard changes?'), findsNothing);
    expect(find.text('draft'), findsOneWidget);
    final project = Project.fromJson({'id': '1', 'name': 'draft', 'env': 'example', 'path': '/draft'});
    session.creations.single.complete(project);
    await tester.pumpAndSettle();
    expect(await result, same(project));
    expect(find.byType(NewProjectDialog), findsNothing);
  });

  testWidgets('transcript and navigation are static and non-interactive with reduced motion', (tester) async {
    await tester.pumpWidget(
      _app(
        const Row(
          children: [
            SizedBox(width: 272, child: SidebarLoading()),
            Expanded(child: TranscriptLoading()),
          ],
        ),
        reduceMotion: true,
      ),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 50),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 2),
    );
    expect(find.byType(TRChatUserBubble), findsWidgets);
    expect(find.byType(TRSkeleton), findsWidgets);
    expect(find.bySemanticsLabel('Loading page'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
}
