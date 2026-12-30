import 'package:unum_app/src/pages/settings_page.dart' show SettingsCategory;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/archive_page.dart';
import 'package:unum_app/src/pages/data_page.dart';
import 'package:unum_app/src/session.dart';

class _ArchiveApi implements CoreApi {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final ids = ['old', 'new'];
  final requests = <(String, String?)>[];
  int pageSize = 50;
  int fileDays = 90;
  @override
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) async {
    expect(summary, isTrue);
    return FileTimeline(fileDays, 0, 0, []);
  }

  @override
  Future<void> setRetention(int days) async {
    fileDays = days;
  }

  final changes = <(int, int)>[];
  @override
  Future<ArchiveList> archiveList({String query = '', String? cursor}) async {
    requests.add((query, cursor));
    final start = int.parse(cursor ?? '0');
    final matches = ids
        .where(
          (id) => 'Chat $id ${id == 'old' ? 'Workspace' : ''}'.toLowerCase().contains(query.toLowerCase()),
        )
        .toList();
    return ArchiveList.fromJson({
      if (start + pageSize < matches.length) 'next_cursor': '${start + pageSize}',
      'days': changes.lastOrNull?.$1 ?? 0,
      'conversations': [
        for (final id in matches.skip(start).take(pageSize))
          {
            'archived_at': now - (id == 'old' ? 8 : 2) * Duration.secondsPerDay,
            'conversation': {
              'id': id,
              'title': 'Chat $id',
              'created_at': 1,
              'updated_at': 1,
              if (id == 'old') 'project': 'p',
            },
          },
      ],
    });
  }

  @override
  Future<int> archiveCount({String? project, int? days}) async => days == 7 && ids.contains('old') ? 1 : 0;
  @override
  Future<TranscriptPage> archivedItems(String id, {int? before}) async => const TranscriptPage([
    UserItem('Question'),
    RequestItem('choice', ChoiceRequest(question: 'Choose', options: ['A', 'B']), RequestChosen(0)),
    AssistantItem('**Answer**'),
  ]);
  @override
  Future<void> setArchiveDays(int days, int maxDeletions) async {
    changes.add((days, maxDeletions));
    if (days == 7) ids.remove('old');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    projects = [
      Project.fromJson({'id': 'p', 'name': 'Workspace', 'env': 'box', 'path': '/test'}),
    ];
  }
  @override
  final _ArchiveApi api = _ArchiveApi();
  final actions = <String>[];
  @override
  Future<void> restoreConversation(String id) async {
    actions.add('restore $id');
    api.ids.remove(id);
    notifyListeners();
  }

  @override
  Future<void> deleteConversation(String id) async {
    actions.add('delete $id');
    api.ids.remove(id);
    notifyListeners();
  }
}

Future<void> _show(WidgetTester t, _Session session, {required bool viewer, bool files = false}) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: viewer
            ? ArchiveSettings(session: session, viewer: true)
            : DataSettings(
                session: session,
                category: files ? SettingsCategory.files : SettingsCategory.archive,
              ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

Future<_Session> _open(WidgetTester t, {bool viewer = true, bool files = false}) async {
  final session = _Session();
  addTearDown(session.dispose);
  await _show(t, session, viewer: viewer, files: files);
  return session;
}

void main() {
  testWidgets('archive rows are lazy and load the next server cursor', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.api.ids.addAll(List.generate(50, (i) => 'entry$i'));
    await _show(t, session, viewer: true);
    expect(find.text('Chat entry47'), findsNothing);
    expect(session.api.requests, [('', null)]);
    await t.scrollUntilVisible(find.text('Chat entry49'), 420, scrollable: find.byType(Scrollable).first);
    await t.pumpAndSettle();
    expect(session.api.requests.last, ('', '50'));
    expect(find.text('Chat entry49'), findsOneWidget);
    expect(session.api.requests, [('', null), ('', '50')]);
    expect(find.text(t.element(find.byType(ArchiveSettings)).l10n.commonLoadMore), findsNothing);
  });

  testWidgets('older archive turns grow above the original scroll anchor', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final older = Completer<TranscriptPage>();
    final reads = <int>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: ReadOnlyTranscript(
            session: session,
            itemStart: 20,
            turnStart: 10,
            items: [
              for (var i = 0; i < 20; i++) ...[UserItem('Now $i'), const AssistantItem('Reply')],
            ],
            older: (before) {
              reads.add(before);
              return older.future;
            },
          ),
        ),
      ),
    );
    await t.pump();
    expect(reads, [20]);
    final anchor = find.text('Now 0');
    final y = t.getTopLeft(anchor).dy;
    older.complete(
      TranscriptPage([
        for (var i = 0; i < 10; i++) ...[UserItem('Then $i'), const AssistantItem('Earlier')],
      ]),
    );
    await t.pumpAndSettle();
    expect(t.getTopLeft(anchor).dy, closeTo(y, 1));
    final position = t.state<ScrollableState>(find.byType(Scrollable).first).position;
    position.jumpTo(-220);
    await t.pumpAndSettle();
    expect(find.text('Then 9'), findsOneWidget);
    expect(reads, [20]);
  });

  testWidgets('archive search by project and read-only transcript', (t) async {
    await _open(t);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'missing');
    await t.pump(const Duration(milliseconds: 250));
    await t.pumpAndSettle();
    final l = t.element(find.byType(ArchiveSettings)).l10n;
    await t.tap(find.widgetWithText(TRNavigationRow, l.archiveNoMatch));
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    expect(find.text('Chat new'), findsOneWidget);
    await t.enterText(find.byType(EditableText), 'WORKspace');
    await t.pump(const Duration(milliseconds: 250));
    await t.pumpAndSettle();
    expect(find.text('Chat new'), findsNothing);
    await t.tap(find.text('Chat old'));
    await t.pumpAndSettle();
    expect(find.byType(ReadOnlyTranscript), findsOneWidget);
    expect(find.text('Question'), findsOneWidget);
    final restore = find.descendant(of: find.byType(TRPaneHeader), matching: find.text('Restore'));
    expect(restore, findsOneWidget);
    expect(t.getCenter(restore).dy, closeTo(t.getCenter(find.text('Chat old').last).dy, 1));
    expect(t.getRect(restore).left, greaterThan(t.getRect(find.text('Chat old').last).right));
    expect(find.byType(ResolvedRequest), findsOneWidget);
    expect(find.byType(RequestCard), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Chat new'), findsNothing);
  });

  testWidgets(
    'file settings expose retention without duplicating the library and confirms file expiry independently',
    (t) async {
      final session = await _open(t, viewer: false, files: true);
      final l = t.element(find.byType(DataSettings)).l10n;
      expect(find.text(l.manageFiles), findsNothing);
      expect(find.text(l.filesRetention), findsOneWidget);
      expect(find.text(l.manageArchive), findsNothing);
      for (final apply in [false, true]) {
        await t.tap(find.text('90 days').first);
        await t.pumpAndSettle();
        await t.tap(find.text('30 days').last);
        await t.pumpAndSettle();
        expect(find.text(l.filesRetentionWarning), findsOneWidget);
        await t.tap(find.text(apply ? 'Apply' : 'Cancel'));
        await t.pumpAndSettle();
        expect(session.api.fileDays, apply ? 30 : 90);
        expect(session.api.changes, isEmpty);
      }
    },
  );

  testWidgets('retention uses archived seconds, confirms the exact maximum and shows expiry', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.api.pageSize = 1;
    session.api.ids.insert(0, 'fresh');
    await _show(t, session, viewer: false);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text('Chat old'), findsNothing);
    Future<void> select(String current, String next) async {
      await t.tap(find.text(current).first);
      await t.pumpAndSettle();
      await t.tap(find.text(next).last);
      await t.pumpAndSettle();
    }

    await select('Unlimited', '7 days');
    await t.pumpAndSettle();
    expect(find.textContaining('1 chat will be permanently deleted immediately'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(session.api.changes, isEmpty);
    await select('Unlimited', '7 days');
    await t.pumpAndSettle();
    await t.tap(find.text('Apply'));
    await t.pumpAndSettle();
    expect(session.api.changes, [(7, 1)]);
    await _show(t, session, viewer: true);
    expect(find.textContaining('Auto-delete:'), findsOneWidget);
    await _show(t, session, viewer: false);
    await select('7 days', 'Unlimited');
    await t.pumpAndSettle();
    expect(session.api.changes.last, (0, 0));
    await _show(t, session, viewer: true);
    expect(find.textContaining('Auto-delete:'), findsNothing);
  });

  testWidgets('restore and confirmed permanent delete remove archive rows', (t) async {
    final session = await _open(t);
    Future<void> action(String label) async {
      await t.tap(find.byType(TRMenu).first);
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }

    await action('Restore');
    expect(session.actions, ['restore old']);
    await action('Delete permanently');
    expect(session.actions, ['restore old']);
    await t.tap(find.text('Delete permanently'));
    await t.pumpAndSettle();
    expect(session.actions, ['restore old', 'delete new']);
    expect(find.text('No archived chats yet.'), findsOneWidget);
  });
}
