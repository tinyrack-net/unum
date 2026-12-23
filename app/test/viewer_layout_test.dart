import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';

// The viewer's header, body and tool rail keep their rects through every
// state change: loading, finding, switching between source and preview,
// and moving to a file of another type.

final header = find.byType(TRPaneHeader);
final rail = find.byType(TRViewerToolbar);
final frame = find.byType(TRViewerFrame);

Rect body(WidgetTester t) {
  final whole = t.getRect(frame);
  return Rect.fromLTRB(whole.left, t.getRect(header).bottom, whole.right, t.getRect(rail).top);
}

Future<void> open(WidgetTester t, List<FileSource> files, double width) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, 720);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: FileWorkspace(
          child: Builder(
            builder: (context) => Center(
              child: TRButton(
                onPressed: () => viewFile(context, files.first, gallery: files),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('open'));
  // The pending file shows a spinner, so the opening transition cannot settle.
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> command(WidgetTester t, String label) async {
  final button = find.descendant(
    of: rail,
    matching: find.byWidgetPredicate((w) => w is TRIconButton && w.label == label),
  );
  if (button.evaluate().isEmpty) {
    await t.tap(find.descendant(of: rail, matching: find.byIcon(LucideIcons.ellipsis)));
    await t.pumpAndSettle();
    await t.tap(find.text(label).last);
  } else {
    await t.tap(button);
  }
  await t.pumpAndSettle();
}

void main() {
  for (final width in [390.0, 1280.0, 3000.0]) {
    for (final name in ['short.txt', 'short.dart', 'short.json']) {
      testWidgets('$name fills the viewport at $width', (t) async {
        await open(t, [FileSource.memory(name, utf8.encode('{}'))], width);
        await t.pumpAndSettle();
        expect(t.getRect(find.byType(TRCodeBlock)), body(t));
        expect(t.widget<TRCodeBlock>(find.byType(TRCodeBlock)).framed, isFalse);
      });
    }
  }
  // No rail scrolls or overflows: wide rails hold every command and compact
  // ones fold secondary commands into the overflow menu.
  for (final width in [320.0, 390.0, 1280.0]) {
    testWidgets('document controls fit its rail at $width', (t) async {
      final files = [
        for (final (name, data) in [
          ('notes.md', '# T\n\ntext'),
          ('page.html', '<p>hi</p>'),
          ('table.csv', List.generate(120, (i) => '$i,b,c').join('\n')),
          ('data.json', '{"a": 1}'),
          ('main.dart', 'void main() {}'),
          ('icon.svg', '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"/>'),
        ])
          FileSource.memory(name, utf8.encode(data)),
      ];
      await open(t, files, width);
      await t.pumpAndSettle();
      for (final file in files) {
        expect(find.text(file.name), findsOneWidget);
        final bounds = t.getRect(rail);
        for (final e
            in find
                .descendant(
                  of: rail,
                  matching: find.byWidgetPredicate(
                    (w) => w is TRIconButton || w is TRToggleGroup || w is TRViewerReadout || w is TRMenu,
                  ),
                )
                .evaluate()) {
          final box = e.renderObject! as RenderBox;
          final rect = box.localToGlobal(Offset.zero) & box.size;
          expect(
            bounds.contains(rect.topLeft) && rect.right <= bounds.right,
            isTrue,
            reason:
                '${file.name} ${e.widget is TRIconButton ? (e.widget as TRIconButton).label : e.widget.runtimeType} $rect in $bounds',
          );
        }
        if (file != files.last) {
          await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Next file'));
          await t.pumpAndSettle();
        }
      }
    });
  }

  for (final width in [320.0, 390.0, 1280.0]) {
    testWidgets('chrome stays put across loading, find, source and file type at $width', (t) async {
      final slow = Completer<List<int>>();
      final files = [
        FileSource('notes.md', () => slow.future, size: 30),
        FileSource.memory('data.json', utf8.encode('{"a": 1}')),
        FileSource.memory('plain.txt', utf8.encode('alpha\nbeta\n' * 40)),
      ];
      await open(t, files, width);
      // Loading already draws the header and the rail.
      final headerRect = t.getRect(header);
      final railRect = t.getRect(rail);
      final bodyRect = body(t);
      expect(railRect.height, TRViewerToolbar.heightOf(t.element(rail)) + TRControlMetrics.borderWidth);
      expect(bodyRect.height, greaterThan(0));
      void same(String state) {
        expect(t.getRect(header), headerRect, reason: '$state header');
        expect(t.getRect(rail), railRect, reason: '$state rail');
        expect(body(t), bodyRect, reason: '$state body');
      }

      slow.complete(utf8.encode('# Title\n\nSome *text* to find.\n'));
      await t.pumpAndSettle();
      same('loaded');
      final scroll = find.descendant(of: rail, matching: find.byType(Scrollable));
      for (final s in scroll.evaluate()) {
        expect(((s as StatefulElement).state as ScrollableState).position.maxScrollExtent, 0);
      }
      await command(t, 'Source');
      same('source');
      await command(t, 'Source');
      same('preview');
      await command(t, 'Search in file');
      expect(find.byType(ViewerFindBar), findsOneWidget);
      // The find bar floats inside the body instead of pushing it down.
      expect(bodyRect.contains(t.getRect(find.byType(ViewerFindBar)).center), isTrue);
      same('finding');
      await t.enterText(find.byType(EditableText), 'text');
      await t.pumpAndSettle();
      same('matches');
      await t.tap(find.descendant(of: find.byType(ViewerFindBar), matching: find.byIcon(LucideIcons.x)));
      await t.pumpAndSettle();
      same('find closed');
      for (final name in ['data.json', 'plain.txt']) {
        await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Next file'));
        await t.pumpAndSettle();
        expect(find.text(name), findsOneWidget);
        same(name);
      }
    });
  }
}
