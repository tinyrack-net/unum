import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/archive_page.dart';
import 'package:unum_app/src/session.dart';

class _Api implements CoreApi {
  @override
  final config = CoreConfig(baseUrl: 'https://demo.invalid', token: null);
  @override
  Future<List<TranscriptItem>> archivedItems(String id) async => [
    const UserItem(
      'Review',
      attachments: [
        ChatAttachment('a', 'notes.md', 'text/plain', 32, null, null),
        ChatAttachment('b', 'plan.md', 'text/plain', 32, null, null),
      ],
    ),
    SubagentItem(
      SubagentRun.fromJson({
        'id': 'agent',
        'batch': 'batch',
        'status': 'completed',
        'model': 'demo',
        'steps': 2,
        'started_at': 1,
        'finished_at': 2,
        'task': {'agent': 'review', 'title': 'Long title ' * 15, 'task': 'Task'},
        'response': 'FirstFinal',
        'result': 'Final',
        'activity': [
          for (var i = 0; i < 2; i++) {'tool': 'read', 'response_offset': 5, 'ok': true, 'output': 'ok'},
        ],
      }),
    ),
    for (var i = 0; i < 12; i++) ...[UserItem('Question $i'), const AssistantItem('Answer')],
  ];
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final api = _Api();
}

void main() {
  testWidgets('archive and inspector share an inset scrolling list and one-line header', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: ArchiveViewer(session: session, id: 'a', title: 'Archive ' * 20),
        ),
      ),
    );
    await t.pumpAndSettle();
    void checkHeader() {
      final header = find.byType(TRPaneHeader).last;
      expect(t.getSize(header).height, TRPaneHeader.restingHeightOf(t.element(header)));
      expect(t.getRect(find.byType(ListView).last).top, t.getRect(header).top);
    }

    checkHeader();
    final grid = find.byType(AttachmentGrid);
    final cards = find.descendant(of: grid, matching: find.byType(TRCard));
    expect(cards, findsNWidgets(2));
    expect(t.getRect(cards.first).top, greaterThan(t.getRect(find.byType(TRPaneHeader)).bottom));
    expect(t.getRect(cards.last).top, t.getRect(cards.first).top);
    expect(t.getRect(cards.last).left - t.getRect(cards.first).right, TRSpacing.small);
    expect(
      t.getRect(find.byType(TRChatUserBubble).first).top - t.getRect(cards.last).bottom,
      TRSpacing.small,
    );
    await t.drag(find.byType(ListView), const Offset(0, -125));
    await t.pumpAndSettle();
    checkHeader();
    await t.tap(find.byKey(const ValueKey('agent')));
    await t.pumpAndSettle();
    checkHeader();
    final answers = t.widgetList<StreamingReply>(find.byType(StreamingReply));
    expect(answers.map((a) => a.text), ['Final', 'First']);
    expect(answers.first.complete, isTrue);
    expect(find.byType(TRChatToolDisclosure), findsOneWidget);
    session.groupTools.value = false;
    await t.pumpAndSettle();
    expect(find.byType(TRChatToolDisclosure), findsNWidgets(2));
  });
}
