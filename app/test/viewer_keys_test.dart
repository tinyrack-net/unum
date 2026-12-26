import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/l10n/localization.dart';

FileSource photo(String name) => FileSource.memory(
  name,
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  ),
);
FileSource note(String name) => FileSource.memory(name, utf8.encode('some words here\n' * 60));

Future<void> open(WidgetTester t, List<FileSource> files) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(2000, 900);
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: FileWorkspace(
          child: Builder(
            builder: (context) => Column(
              children: [
                TRButton(
                  onPressed: () => viewFile(context, files[1], gallery: files),
                  child: const Text('open'),
                ),
                const Expanded(
                  child: FocusScope(
                    child: SelectionArea(child: Center(child: Text('transcript words'))),
                  ),
                ),
                const TextField(key: Key('composer')),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
  expect(find.text('2 / 3'), findsOneWidget);
}

Future<void> click(WidgetTester t, Offset at) async {
  await t.tapAt(at, kind: PointerDeviceKind.mouse);
  await t.pumpAndSettle(const Duration(milliseconds: 400));
}

Future<void> header(WidgetTester t, IconData icon) async {
  if (find.byIcon(icon).evaluate().isEmpty) {
    await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
    await t.pumpAndSettle();
  }
  await t.tap(find.byIcon(icon));
}

Future<void> works(WidgetTester t) async {
  await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
  await t.pumpAndSettle();
  expect(find.text('3 / 3'), findsOneWidget);
  await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
  await t.pumpAndSettle();
  expect(find.text('2 / 3'), findsOneWidget);
}

void main() {
  final composer = find.byKey(const Key('composer'));
  for (final (kind, make) in [('image', photo), ('text', note)]) {
    final ext = kind == 'image' ? 'png' : 'txt';
    List<FileSource> files() => [
      for (final n in ['a', 'b', 'c']) make('$n.$ext'),
    ];
    Offset body(WidgetTester t) => t.getCenter(find.byType(TRViewerFrame));

    testWidgets('$kind: just opened', (t) async {
      await open(t, files());
      await works(t);
    });
    testWidgets('$kind: composer, then viewer body', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await click(t, body(t));
      await works(t);
    });
    testWidgets('$kind: composer, then viewer header', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await click(t, t.getCenter(find.byType(TRPaneHeader)));
      await works(t);
    });
    testWidgets('$kind: transcript clicked', (t) async {
      await open(t, files());
      await click(t, t.getCenter(find.text('transcript words')));
      await works(t);
    });
    testWidgets('$kind: transcript, then viewer body', (t) async {
      await open(t, files());
      await click(t, t.getCenter(find.text('transcript words')));
      await click(t, body(t));
      await works(t);
    });
    testWidgets('$kind: expand', (t) async {
      await open(t, files());
      await header(t, LucideIcons.maximize);
      await t.pumpAndSettle();
      await works(t);
    });
    testWidgets('$kind: composer, expand', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await header(t, LucideIcons.maximize);
      await t.pumpAndSettle();
      await works(t);
    });
    testWidgets('$kind: expand, restore', (t) async {
      await open(t, files());
      await header(t, LucideIcons.maximize);
      await t.pumpAndSettle();
      await header(t, LucideIcons.minimize);
      await t.pumpAndSettle();
      await works(t);
    });
    testWidgets('$kind: info opened and dismissed', (t) async {
      await open(t, files());
      await header(t, LucideIcons.info);
      await t.pumpAndSettle();
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await works(t);
    });
    testWidgets('$kind: composer focused then reopened', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      await works(t);
    });
    testWidgets('$kind: pressing past either edge keeps navigation alive', (t) async {
      await open(t, files());
      for (final (key, back, edge) in [
        (LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowLeft, '3 / 3'),
        (LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowRight, '1 / 3'),
      ]) {
        for (var i = 0; i < 4; i++) {
          await t.sendKeyEvent(key);
          await t.pumpAndSettle();
        }
        expect(find.text(edge), findsOneWidget);
        await t.sendKeyEvent(back);
        await t.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);
      }
    });
    testWidgets('$kind: composer, then blank chat space', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await click(t, t.getTopLeft(find.byType(FileWorkspace)) + const Offset(5, 5));
      await works(t);
    });
    testWidgets('$kind: typing in composer keeps arrows', (t) async {
      await open(t, files());
      await click(t, t.getCenter(composer));
      await t.enterText(composer, 'abc');
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      final input = t.state<EditableTextState>(
        find.descendant(of: composer, matching: find.byType(EditableText)),
      );
      expect(input.textEditingValue.selection.baseOffset, 2);
    });
    testWidgets('$kind: resizing the split keeps navigation', (t) async {
      await open(t, files());
      final edge = t.getTopLeft(find.byType(TRViewerFrame)).dx;
      await t.dragFrom(Offset(edge - 1, 450), const Offset(-60, 0), kind: PointerDeviceKind.mouse);
      await t.pumpAndSettle();
      expect(t.getTopLeft(find.byType(TRViewerFrame)).dx, lessThan(edge));
      await works(t);
    });
    testWidgets('$kind: closing releases the arrows', (t) async {
      await open(t, files());
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(TRViewerFrame), findsNothing);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });
  }
  testWidgets('an open header menu keeps the arrows until it closes', (t) async {
    await open(t, [photo('a.png'), photo('b.png'), photo('c.png')]);
    await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
    await t.pumpAndSettle();
    expect(find.byIcon(LucideIcons.info), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
    await t.pumpAndSettle();
    expect(find.byIcon(LucideIcons.info), findsNothing);
    await works(t);
  });
  for (final key in [
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.tab,
  ]) {
    testWidgets('Escape closes only the header menu after ${key.keyLabel}', (t) async {
      await open(t, [photo('a.png'), photo('b.png'), photo('c.png')]);
      await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
      await t.pumpAndSettle();
      await t.sendKeyEvent(key);
      await t.pumpAndSettle();
      expect(find.byIcon(LucideIcons.info), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byIcon(LucideIcons.info), findsNothing);
      expect(find.text('2 / 3'), findsOneWidget);
      await works(t);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(TRViewerFrame), findsNothing);
    });
  }
  testWidgets('Escape closes the find bar before the viewer', (t) async {
    await open(t, [note('a.txt'), note('b.txt'), note('c.txt')]);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    final field = find.descendant(of: find.byType(TRViewerFrame), matching: find.byType(EditableText));
    expect(field, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(field, findsNothing);
    await works(t);
  });
  testWidgets('the find field keeps arrows for its caret', (t) async {
    await open(t, [note('a.txt'), note('b.txt'), note('c.txt')]);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    final field = find.descendant(of: find.byType(TRViewerFrame), matching: find.byType(EditableText));
    await t.enterText(field, 'words');
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(t.state<EditableTextState>(field).textEditingValue.selection.baseOffset, 4);
  });
}
