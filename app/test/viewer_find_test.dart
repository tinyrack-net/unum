import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart' show RenderParagraph;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/renderers.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';

Future<void> open(WidgetTester t, String name, String data) async {
  await t.binding.setSurfaceSize(const Size(320, 600));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final preview = await loadPreview(FileSource.memory(name, utf8.encode(data)));
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: PreviewBody(preview: preview)),
    ),
  );
}

// An in-memory PDF with searchable text on two pages, no external fixture.
String pdf() {
  const content = 'BT /F1 16 Tf 25 600 Td (Needle) Tj ET';
  final body = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (final entry in [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>',
    for (var i = 0; i < 2; i++) '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 720] /Resources << /Font << /F1 5 0 R >> >> /Contents 6 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length ${content.length} >>\nstream\n$content\nendstream',
  ]) {
    offsets.add(body.length);
    body.writeln('${offsets.length} 0 obj\n$entry\nendobj');
  }
  final start = body.length;
  body.writeln('xref\n0 7\n0000000000 65535 f ');
  for (final offset in offsets) {
    body.writeln('${offset.toString().padLeft(10, '0')} 00000 n ');
  }
  body.writeln('trailer\n<< /Root 1 0 R /Size 7 >>\nstartxref\n$start\n%%EOF');
  return body.toString();
}

/// Runs a rail command, through the overflow menu on compact rails.
Future<void> command(WidgetTester t, String label) async {
  final rail = find.byType(TRViewerToolbar);
  final button = find.descendant(
    of: rail,
    matching: find.byWidgetPredicate((w) => w is TRIconButton && w.label == label),
  );
  if (button.evaluate().isEmpty) {
    await t.tap(find.descendant(of: rail, matching: find.byIcon(LucideIcons.ellipsis)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text(label).last);
  } else {
    await t.tap(button);
  }
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  final input = find.byType(EditableText);
  testWidgets('find highlights literal occurrences, jumps with context and wraps both ways', (t) async {
    await open(t, 'note.txt', 'a. A. ab\n${'middle\n' * 1000}before\nlast A.\nafter');
    await t.pumpAndSettle();
    final body = t.getRect(find.byType(TRCodeBlock));
    await command(t, 'Search in file');
    await t.pumpAndSettle();
    // The find bar floats over the text; the first line starts below it.
    final bar = t.getRect(find.byType(ViewerFindBar));
    expect(t.getRect(find.byType(CustomScrollView)).top, body.top - TRSpacing.large);
    expect(t.getRect(find.text('a. A. ab', findRichText: true)).top, greaterThanOrEqualTo(bar.bottom));
    await t.enterText(input, 'a.');
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    Rect action(IconData icon) =>
        t.getRect(find.ancestor(of: find.byIcon(icon), matching: find.byType(TRIconButton)));
    final previous = action(LucideIcons.chevronUp);
    final next = action(LucideIcons.chevronDown);
    expect(next.left - previous.right, TRSpacing.extraSmall);
    expect(action(LucideIcons.x).left - next.right, TRSpacing.extraSmall);
    expect(previous.size, next.size);
    expect(previous.center.dy, next.center.dy);
    List<Color?> highlights() =>
        (t.widget<RichText>(find.text('a. A. ab', findRichText: true)).text as TextSpan).children!
            .where((s) => s.style?.backgroundColor != null)
            .map((s) => s.style?.backgroundColor)
            .toList();
    final first = highlights();
    expect(first.toSet(), hasLength(2));
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(highlights(), first.reversed);
    await t.tap(find.byIcon(LucideIcons.chevronDown));
    await t.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    expect(find.text('before', findRichText: true).hitTestable(), findsOneWidget);
    expect(find.text('last A.', findRichText: true).hitTestable(), findsOneWidget);
    expect(find.text('after', findRichText: true).hitTestable(), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronDown));
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronUp));
    await t.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    await t.enterText(input, 'missing');
    await t.pumpAndSettle();
    expect(find.text('No matching lines'), findsOneWidget);
    await t.enterText(input, '');
    await t.pumpAndSettle();
    expect(find.text('a. A. ab', findRichText: true), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(TRCodeBlock), findsOneWidget);
  });

  testWidgets('plain JSON search spans chunk boundaries and caps frequent hits', (t) async {
    await open(t, 'large.json', '"${'a' * 4093}needle${'b' * 600000}"');
    await t.pumpAndSettle();
    expect(find.byType(TRCodeBlock), findsNothing);
    await command(t, 'Search in file');
    await t.enterText(input, 'needle');
    await t.pumpAndSettle();
    expect(find.text('1 / 1'), findsOneWidget);
    await t.enterText(input, 'b');
    await t.pumpAndSettle();
    expect(find.text('1 / 10000+'), findsOneWidget);
  });
  testWidgets('jump reveals the hit within a long wrapped line', (t) async {
    final line = '${'word ' * 800}끝';
    await open(t, 'note.txt', '$line\n${'more\n' * 50}');
    await t.pumpAndSettle();
    await command(t, 'Search in file');
    await t.pumpAndSettle();
    await t.enterText(input, '끝');
    await t.pumpAndSettle();
    final paragraph = t.renderObject<RenderParagraph>(find.text(line, findRichText: true));
    final caret = paragraph.getOffsetForCaret(TextPosition(offset: line.length - 1), Rect.zero);
    expect(t.getRect(find.byType(CustomScrollView)).contains(paragraph.localToGlobal(caret)), isTrue);
  });

  testWidgets('PDF search moves between pages, resets and accepts only valid page numbers', (t) async {
    Pdfrx.cacheDirectoryPath = Directory.systemTemp.path;
    await open(t, 'note.pdf', pdf());
    Future<void> until(bool Function() ready) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue);
    }

    await until(() => find.text('1 / 2').evaluate().isNotEmpty);
    final viewer = t.widget<PdfViewer>(find.byType(PdfViewer));
    final controller = viewer.controller!;
    expect(viewer.params.pagePaintCallbacks, isNotEmpty);
    final page = t.getRect(find.byType(PdfViewer));
    await command(t, 'Search in file');
    await t.enterText(input, 'needle');
    expect(t.getRect(find.byType(PdfViewer)), page);
    // The page readout also reads "1 / 2"; count matches in the bar only.
    Finder matches(String text) => find.descendant(of: find.byType(ViewerFindBar), matching: find.text(text));
    await until(() => matches('1 / 2').evaluate().isNotEmpty);
    await t.tap(find.byIcon(LucideIcons.chevronDown));
    await until(() => controller.pageNumber == 2 && matches('2 / 2').evaluate().isNotEmpty);
    await t.enterText(input, 'absent');
    await until(() => find.text('No matches').evaluate().isNotEmpty);
    await t.tap(find.descendant(of: find.byType(ViewerFindBar), matching: find.byIcon(LucideIcons.x)));
    await t.pump();
    await t.tap(find.text('2 / 2'));
    await t.pump();
    for (final text in ['0', '3', 'x']) {
      await t.enterText(input, text);
      await t.pump();
      expect(t.widget<TRTextField>(find.byType(TRTextField)).invalid, isTrue);
    }
    await t.enterText(input, '1');
    await t.pump();
    await t.testTextInput.receiveAction(TextInputAction.go);
    await until(() => controller.pageNumber == 1 && find.text('1 / 2').evaluate().isNotEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 1));
  });
}
