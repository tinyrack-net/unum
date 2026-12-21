import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'capture_scene.dart';

Future<void> ctrl(WidgetTester t, LogicalKeyboardKey key) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(key);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pumpAndSettle();
}

Future<void> frames(WidgetTester t) async {
  for (var i = 0; i < 9; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final loader = FontLoader('packages/tinyrack_ui/PretendardJPVariable')
      ..addFont(rootBundle.load('packages/tinyrack_ui/assets/fonts/PretendardJPVariable.ttf'));
    await loader.load();
  });

  for (final mobile in [true, false]) {
    testWidgets('search across groups and open a matched message (mobile: $mobile)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(scene('chat.activity'));
      await frames(t);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await frames(t);
      expect(find.byType(TRDialog), mobile ? findsNothing : findsOneWidget);
      final query = find.descendant(
        of: find.byKey(const ValueKey('unified-search')),
        matching: find.byType(EditableText),
      );
      expect(query, findsOneWidget);
      await t.enterText(query, 'review');
      await t.pump(const Duration(milliseconds: 250));
      await frames(t);
      expect(find.textContaining('Review build.', findRichText: true), findsWidgets);
      expect(find.text('View all'), findsWidgets);
      final tabs = find.byType(TRTabs);
      final all = find.descendant(of: tabs, matching: find.text('All'));
      final notes = find.descendant(of: tabs, matching: find.text('Notes'));
      final files = find.descendant(of: tabs, matching: find.text('Files'));
      expect(t.getRect(files).right, lessThanOrEqualTo(t.getRect(tabs).right));
      final last = t.widget<TRTabs>(tabs).tabs.last;
      expect(last.value, mobile ? 'file' : 'project');
      final edge = find.byKey(ValueKey('tr-tabs-tab-${last.value}'));
      expect(t.getRect(edge).right, lessThanOrEqualTo(t.getRect(tabs).right));
      await t.tap(notes);
      await frames(t);
      expect(t.widget<TRTabs>(tabs).value, 'note');
      expect(t.widget<EditableText>(query).controller.text, 'review');
      expect(find.textContaining('Review build.', findRichText: true), findsNothing);
      await t.tap(all);
      await frames(t);
      expect(t.widget<TRTabs>(tabs).value, 'all');
      expect(find.textContaining('Review build.', findRichText: true), findsWidgets);
      final more = find.byWidgetPredicate((w) => w is TRMenu && w.label == 'Search filters');
      await t.tap(more);
      await frames(t);
      await t.tap(find.widgetWithText(TRMenuItem, 'Skills').last);
      await frames(t);
      expect(t.widget<TRTabs>(tabs).value, 'skill');
      expect(
        t.getRect(find.byKey(const ValueKey('tr-tabs-tab-skill'))).right,
        lessThanOrEqualTo(t.getRect(tabs).right + .01),
      );
      expect(t.widget<EditableText>(query).controller.text, 'review');
      await t.enterText(query, '');
      await frames(t);
      await t.enterText(query, '#review');
      await frames(t);
      await t.enterText(query, 'review');
      await frames(t);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await frames(t);
      expect(query, findsNothing);
      if (mobile) {
        await t.binding.handlePopRoute();
        await frames(t);
        expect(t.widget<EditableText>(query).controller.text, 'review');
        await t.binding.handlePopRoute();
        await frames(t);
        expect(query, findsNothing);
      }
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('composing Korean text and typing ? do not trigger shell shortcuts', (t) async {
    await t.pumpWidget(scene('chat.new'));
    await t.pumpAndSettle();
    final editor = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(EditableText));
    await t.enterText(editor, '한');
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.slash);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pumpAndSettle();
    expect(find.byType(TRDialog), findsNothing);
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '한',
        composing: TextRange(start: 0, end: 1),
        selection: TextSelection.collapsed(offset: 1),
      ),
    );
    await t.pump();
    await ctrl(t, LogicalKeyboardKey.keyK);
    expect(find.byType(TRDialog), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('direct project and chat shortcuts scope results; model shortcut opens selector', (t) async {
    await t.pumpWidget(scene('chat.new'));
    await t.pumpAndSettle();
    final query = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
    for (final (key, prefix) in [(LogicalKeyboardKey.keyO, '@'), (LogicalKeyboardKey.keyP, '#')]) {
      await ctrl(t, key);
      expect(t.widget<EditableText>(query).controller.text, prefix);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }
    await ctrl(t, LogicalKeyboardKey.slash);
    expect(find.byType(EditableText), findsAtLeastNWidgets(2));
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('palette navigates with arrows and Enter, Esc restores the draft', (t) async {
    await t.pumpWidget(scene('chat.new'));
    await t.pumpAndSettle();
    final editor = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(EditableText));
    await t.enterText(editor, 'draft');
    await ctrl(t, LogicalKeyboardKey.keyK);
    final query = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
    expect(query, findsOneWidget);
    await t.enterText(query, '>');
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await t.pumpAndSettle();
    final rows = t.widgetList<TRNavigationRow>(
      find.descendant(of: find.byType(TRDialog), matching: find.byType(TRNavigationRow)),
    );
    expect(rows.elementAt(1).selected, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(query, findsNothing);
    expect(t.widget<EditableText>(editor).controller.text, 'draft');
    await ctrl(t, LogicalKeyboardKey.keyK);
    await t.enterText(query, '>keyboard shortcuts');
    await t.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(TRNavigationRow),
        matching: find.text("Keyboard shortcuts", findRichText: true),
      ),
      findsOneWidget,
    );
    expect(t.widget<EditableText>(query).focusNode.hasFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(query).controller.text, '?');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
