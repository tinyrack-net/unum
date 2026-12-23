import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/renderers.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/asset_documents.dart';

const _failed = 'Could not copy to the clipboard.';

Widget _host(Widget child) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: TRFeedbackRegion(
    semanticLabel: 'Notifications',
    child: Scaffold(body: child),
  ),
);

List<Completer<void>> _clipboard(WidgetTester tester, String expected) {
  final writes = <Completer<void>>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method != 'Clipboard.setData') return null;
    expect(call.arguments, {'text': expected});
    final write = Completer<void>();
    writes.add(write);
    await write.future;
    return null;
  });
  return writes;
}

void main() {
  for (final viewer in [false, true]) {
    final name = viewer ? 'viewer' : 'chat';
    Widget subject(String text) {
      if (!viewer) return Center(child: CopyIconButton(text: text));
      final data = utf8.encode(text);
      return PreviewBody(
        preview: Preview(FileSource.memory('note.txt', data), FileKind.text, data, text: text),
      );
    }

    testWidgets('$name waits for clipboard and ignores stale writes and timers', (t) async {
      final writes = _clipboard(t, 'one');
      await t.pumpWidget(_host(subject('one')));
      final copy = find.byIcon(LucideIcons.copy);
      final check = find.byIcon(LucideIcons.check);
      await t.tap(copy);
      await t.pump();
      expect(check, findsNothing);
      await t.tap(copy);
      writes[1].complete();
      await t.pumpAndSettle();
      expect(check, findsOneWidget);
      writes.first.completeError(PlatformException(code: 'denied'));
      await t.pump();
      expect(find.text(_failed), findsNothing);
      await t.pump(TRMotion.feedback ~/ 2);
      await t.tap(check);
      await t.pump();
      expect(check, findsNothing);
      writes.last.complete();
      await t.pumpAndSettle();
      await t.pump(TRMotion.feedback ~/ 2);
      expect(check, findsOneWidget);
      await t.pump(TRMotion.feedback);
      expect(copy, findsOneWidget);
      await t.tap(copy);
      await t.pumpWidget(_host(subject('two')));
      writes.last.complete();
      await t.pumpAndSettle();
      expect(check, findsNothing);
    });

    testWidgets('$name reports a rejected write without a check', (t) async {
      final writes = _clipboard(t, 'one');
      await t.pumpWidget(_host(subject('one')));
      await t.tap(find.byIcon(LucideIcons.copy));
      writes.single.completeError(viewer ? PlatformException(code: 'denied') : MissingPluginException());
      await t.pumpAndSettle();
      expect(find.text(_failed), findsOneWidget);
      expect(find.byIcon(LucideIcons.check), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final skill in [false, true]) {
    testWidgets('document copy reports failure and ignores a previous selection (skill: $skill)', (t) async {
      final draft = AssetDocuments({if (skill) '': 'body', 'a.md': 'one', 'b.md': 'two'}, selected: 'a.md');
      addTearDown(draft.dispose);
      final writes = _clipboard(t, 'one');
      await t.pumpWidget(_host(AssetContent(draft)));
      Future<void> copy() async {
        await t.tap(find.byWidgetPredicate((w) => w is TRMenu && w.label == 'File actions'));
        await t.pumpAndSettle();
        await t.tap(find.text('Copy contents'));
        await t.pumpAndSettle();
      }

      await copy();
      draft.select('b.md');
      await t.pumpAndSettle();
      writes.single.complete();
      await t.pumpAndSettle();
      expect(find.text('Copied'), findsNothing);
      draft.select('a.md');
      await t.pumpAndSettle();
      await copy();
      writes.last.completeError(PlatformException(code: 'denied'));
      await t.pumpAndSettle();
      expect(find.text(_failed), findsOneWidget);
      expect(find.text('Copied'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
