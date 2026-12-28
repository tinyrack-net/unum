import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/result_visibility.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/chat/transcript_extent.dart';
import 'package:unum_app/src/core_client.dart';

import 'support/chat_navigation.dart';

void main() {
  testWidgets('both slivers remap mounted rows relative to a moving center', (t) async {
    const center = ValueKey('center');
    Future<void> show(List<String> rows) async {
      final split = rows.indexOf('origin');
      final extents = [for (final _ in rows) TranscriptExtent(32)];
      final keys = {for (var i = 0; i < rows.length; i++) i: ValueKey(rows[i])};
      TranscriptDelegate delegate(bool reverse) => TranscriptDelegate(
        rowKeys: keys,
        split: split,
        reverse: reverse,
        extents: extents,
        builder: (i) => StatefulBuilder(builder: (_, _) => SizedBox(height: 32, child: Text(rows[i]))),
      );
      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: CustomScrollView(
            center: center,
            anchor: 0.5,
            slivers: [
              SliverList(delegate: delegate(true)),
              SliverList(key: center, delegate: delegate(false)),
            ],
          ),
        ),
      );
    }

    State state(String text) => t.state(find.widgetWithText(StatefulBuilder, text));
    await show(['older', 'origin', 'newer']);
    final older = state('older');
    final newer = state('newer');
    await show(['older', 'before', 'origin', 'after', 'newer']);
    expect(state('older'), same(older));
    expect(state('newer'), same(newer));
  });

  testWidgets('grouping earlier calls moves the grid and reply without remounting them', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(480, 1200);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    final grouped = t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools;
    grouped.value = false;
    socket.snapshot(const [
      UserItem('show files'),
      ToolItem('one', 'read', {}, ok: true),
      ToolItem('two', 'read', {}, ok: true),
      AssistantAttachmentItem(ChatAttachment('a', 'one.txt', 'text/plain', 1, null, null)),
      AssistantItem('done'),
    ]);
    await t.pumpAndSettle();
    final grid = find.byType(AttachmentGrid);
    final reply = find.byType(StreamingReply);
    final before = t.getTopLeft(grid).dy;
    final files = t.state(grid);
    final answer = t.state(reply);
    for (final value in [true, false]) {
      grouped.value = value;
      await t.pumpAndSettle();
      expect(t.getTopLeft(grid).dy, value ? lessThan(before) : closeTo(before, 1));
      expect(t.state(grid), same(files));
      expect(t.state(reply), same(answer));
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('refreshed snapshots keep repeated file rows distinct when a call appears', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(480, 1200);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value = false;
    Future<void> snapshot(bool withCall) async {
      final file = ChatAttachment('a', 'one.txt', 'text/plain', 1, null, null);
      socket.snapshot([
        const UserItem('show files'),
        if (withCall) const ToolItem('one', 'read', {}, ok: true),
        AssistantAttachmentItem(file),
        const AssistantItem('again'),
        AssistantAttachmentItem(file),
        const AssistantItem('done'),
      ]);
      await t.pump();
      await t.pumpAndSettle();
    }

    await snapshot(false);
    final grids = find.byType(AttachmentGrid);
    expect(grids, findsNWidgets(2));
    int index() => t.element(grids.first).findAncestorWidgetOfExactType<IndexedSemantics>()!.index;
    final before = index();
    final first = t.state(grids.first);
    final last = t.state(grids.last);
    t.widget<ResultVisibility>(find.byType(ResultVisibility)).refresh();
    await snapshot(true);
    expect(index(), greaterThan(before));
    expect(t.state(grids.first), same(first));
    expect(t.state(grids.last), same(last));
    await t.pumpWidget(const SizedBox());
  });
}
