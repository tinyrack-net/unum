import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/chat/model_picker.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/pages/capsules_page.dart';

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

  testWidgets('desktop search holds its frame and blocks stale results', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 800);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(scene('chat.activity'));
    await frames(t);
    final gate = (t.widget<UnumApp>(find.byType(UnumApp)).session as DemoSession).backend.gate;
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(t);
    final field = find.byKey(const ValueKey('unified-search'));
    final query = find.descendant(of: field, matching: find.byType(EditableText));
    final footer = find.textContaining('Enter Open', findRichText: true);
    final body = find.descendant(of: find.byType(TRDialog), matching: find.byType(TRScrollArea)).last;
    List<Rect> frame() => [field, find.byType(TRTabs), body, footer].map((f) => t.getRect(f)).toList();
    final initial = frame();
    await t.enterText(query, 'review');
    await frames(t);
    expect(frame(), initial);
    final hit = find.textContaining('Review build.', findRichText: true);
    expect(hit, findsWidgets);
    gate.arm(NextResult.hold);
    await t.enterText(query, 'zzzzzzz');
    await t.pump();
    expect(frame(), initial);
    expect(hit, findsWidgets);
    await t.pump(const Duration(milliseconds: 210));
    await t.pump(const Duration(milliseconds: 160));
    expect(find.descendant(of: field, matching: find.byType(TRSpinner)), findsOneWidget);
    expect(frame(), initial);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(hit, findsWidgets);
    gate.resume();
    await frames(t);
    expect(hit, findsNothing);
    expect(frame(), initial);
    expect(t.getCenter(find.text('No results', findRichText: true)).dy, closeTo(t.getCenter(body).dy, 1));
    await t.tap(find.byKey(const ValueKey('tr-tabs-tab-note')));
    await frames(t);
    expect(frame(), initial);
    gate.arm(NextResult.serverError);
    await t.enterText(query, 'missing');
    await frames(t);
    expect(find.textContaining('Could not load results', findRichText: true), findsOneWidget);
    expect(frame(), initial);
    expect(t.widget<EditableText>(query).focusNode.hasFocus, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('search states use the space between tabs and keyboard exactly once', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetViewInsets);
    final app = scene('chat.activity');
    await t.pumpWidget(app);
    await frames(t);
    final gate = (t.widget<UnumApp>(find.byType(UnumApp)).session as DemoSession).backend.gate;
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(t);
    t.view.viewInsets = const FakeViewPadding(bottom: 361);
    await t.pump();
    await t.tap(find.byKey(const ValueKey('tr-tabs-tab-note')));
    await frames(t);
    final query = find.descendant(
      of: find.byKey(const ValueKey('unified-search')),
      matching: find.byType(EditableText),
    );
    final empty = find.text('No results', findRichText: true);
    final spinner = find.byType(TRSpinner);
    void checkCentered(Finder target) {
      final top = t.getRect(find.byType(TRTabs)).bottom;
      final bottom = t.view.physicalSize.height - t.view.viewInsets.bottom;
      final rect = t.getRect(target);
      expect(rect.center.dx, closeTo(t.view.physicalSize.width / 2, 1));
      expect(rect.center.dy, closeTo((top + bottom) / 2, 1));
      expect(rect.top, greaterThanOrEqualTo(top));
      expect(rect.bottom, lessThanOrEqualTo(bottom));
    }

    gate.arm(NextResult.hold);
    await t.enterText(query, '안녕');
    await t.pump(const Duration(milliseconds: 210));
    expect(gate.waiting, isTrue);
    expect(spinner, findsNothing);
    expect(empty, findsNothing);
    await t.pump(const Duration(milliseconds: 160));
    checkCentered(spinner);
    gate.resume();
    await frames(t);
    expect(spinner, findsNothing);
    checkCentered(empty);
    t.view.resetViewInsets();
    await frames(t);
    checkCentered(empty);
    t.view.physicalSize = const Size(320, 568);
    t.view.viewInsets = const FakeViewPadding(bottom: 270);
    await frames(t);
    checkCentered(empty);
    gate.arm(NextResult.serverError);
    await t.enterText(query, 'missing');
    await frames(t);
    final retry = find.textContaining('Could not load results', findRichText: true);
    checkCentered(retry);
    await t.tap(retry);
    await frames(t);
    checkCentered(empty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Ctrl+4 opens the capsule library below Notes', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 800);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(scene('chat.new'));
    await frames(t);
    final sidebar = find.byType(TRAppShellSidebar);
    final rows = t.widgetList<TRNavigationRow>(
      find.descendant(of: sidebar, matching: find.byType(TRNavigationRow)),
    );
    final labels = rows.map((r) => r.label).whereType<Text>().map((w) => w.data).toList();
    expect(labels, contains('Notes'));
    expect(labels[labels.indexOf('Notes') + 1], 'Capsules');
    await ctrl(t, LogicalKeyboardKey.digit4);
    expect(t.widget<CapsulesSettings>(find.byType(CapsulesSettings)).name, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final mobile in [true, false]) {
    testWidgets('capsule search pushes an explicit launch and preserves Back (mobile: $mobile)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(scene('chat.new'));
      await frames(t);
      await ctrl(t, LogicalKeyboardKey.keyK);
      final query = find.descendant(
        of: find.byKey(const ValueKey('unified-search')),
        matching: find.byType(EditableText),
      );
      await t.enterText(query, 'Dashboard 1');
      await frames(t);
      await t.tap(
        find
            .descendant(
              of: find.byType(TRNavigationRow),
              matching: find.text('Dashboard 1', findRichText: true),
            )
            .first,
      );
      await frames(t);
      final page = t.widget<CapsulesSettings>(find.byType(CapsulesSettings));
      expect(page.name, 'Dashboard 1');
      expect(page.launch!.id, page.name);
      expect(page.launch!.revision, isNull);
      await t.binding.handlePopRoute();
      await frames(t);
      if (mobile) {
        expect(t.widget<EditableText>(query).controller.text, 'Dashboard 1');
      } else {
        expect(find.byType(TRChatComposer), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox.shrink());
    });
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
      if (!mobile) expect(t.getRect(files).right, lessThanOrEqualTo(t.getRect(tabs).right));
      final last = t.widget<TRTabs>(tabs).tabs.last;
      expect(last.value, mobile ? 'note' : 'project');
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
      if (mobile) expect(find.widgetWithText(TRMenuItem, 'Files'), findsOneWidget);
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
  testWidgets('direct project and chat shortcuts scope results; model shortcut opens the chat setup', (
    t,
  ) async {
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
    expect(find.byType(ModelSelect), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  for (final mobile in [false, true]) {
    testWidgets('lazy scoped pages retain focus and reveal unbuilt selections (mobile: $mobile)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
      addTearDown(t.view.reset);
      await t.pumpWidget(scene('chat.activity'));
      await frames(t);
      final backend = (t.widget<UnumApp>(find.byType(UnumApp)).session as DemoSession).backend;
      for (var i = 0; i < 43; i++) {
        backend.summaries.add(backend.summary('result-$i', 'Needle $i'));
      }
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await frames(t);
      final query = find.descendant(
        of: find.byKey(const ValueKey('unified-search')),
        matching: find.byType(EditableText),
      );
      await t.enterText(query, '#Needle');
      await frames(t);
      final results = find.byKey(const ValueKey('search-results'));
      final rows = find.descendant(of: results, matching: find.byType(TRNavigationRow));
      final scroll = t.widget<CustomScrollView>(results).controller!;
      Finder hit(int i) => find.descendant(of: results, matching: find.text('Needle $i', findRichText: true));
      expect(hit(0), findsOneWidget);
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      backend.gate.arm(NextResult.hold);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await frames(t);
      expect(backend.gate.waiting, isTrue);
      expect(hit(19), findsOneWidget);
      final offset = scroll.offset;
      backend.gate.resume();
      await frames(t);
      expect(scroll.offset, closeTo(offset, 1));
      expect(hit(20), findsOneWidget);
      expect(hit(39), findsNothing);
      backend.gate.arm(NextResult.serverError);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await frames(t);
      final retry = find.textContaining('Could not load results', findRichText: true);
      expect(hit(39), findsOneWidget);
      expect(retry, findsOneWidget);
      await t.ensureVisible(retry);
      await t.pump();
      await t.tap(retry);
      await frames(t);
      expect(retry, findsNothing);
      expect(rows.evaluate().length, lessThan(43));
      expect(hit(0), findsNothing);
      scroll.jumpTo(0);
      await frames(t);
      expect(hit(42), findsNothing);
      await t.tap(query);
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await frames(t);
      expect(hit(42).hitTestable(), findsOneWidget);
      expect(find.text('Load more'), findsNothing);
      expect(t.widget<EditableText>(query).focusNode.hasFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await frames(t);
      expect(hit(0).hitTestable(), findsOneWidget);
      await t.enterText(query, '#Needle 42');
      await frames(t);
      expect(scroll.offset, 0);
      expect(hit(42), findsOneWidget);
      expect(rows, findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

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
