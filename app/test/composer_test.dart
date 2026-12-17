import 'package:agent_app/src/chat/composer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

Widget _host(Widget child) => MaterialApp(
  theme: TinyrackTheme.dark(),
  home: Scaffold(body: Center(child: child)),
);

/// Hardware-keyboard platforms, where Enter sends.
final _desktop = TargetPlatformVariant.desktop();

void main() {
  testWidgets('Enter sends and clears the input', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: false)));
    await tester.enterText(find.byType(EditableText), 'hello');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, ['hello']);
    expect(find.text('hello'), findsNothing);
  }, variant: _desktop);

  testWidgets('Shift+Enter does not send', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: false)));
    await tester.enterText(find.byType(EditableText), 'line one');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(sent, isEmpty);
  }, variant: _desktop);

  testWidgets('Enter while an IME is composing does not send', (tester) async {
    final sent = <String>[];
    final controller = TextEditingController();
    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: false, controller: controller)));
    await tester.showKeyboard(find.byType(EditableText));
    // Korean input: the last syllable is still being composed.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '안녕',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 1, end: 2),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);
  }, variant: _desktop);

  testWidgets('does not send while busy or empty', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: true)));
    await tester.enterText(find.byType(EditableText), 'hello');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);

    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: false)));
    await tester.enterText(find.byType(EditableText), '   ');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);
  }, variant: _desktop);

  testWidgets('on phones Enter is a line break and the button sends', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_host(Composer(onSend: sent.add, busy: false)));
    await tester.enterText(find.byType(EditableText), 'hello');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);

    await tester.tap(find.byType(TRIconButton));
    await tester.pump();
    expect(sent, ['hello']);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));
}
