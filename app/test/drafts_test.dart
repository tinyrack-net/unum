import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/chat/drafts.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';

void main() {
  final api = CoreApi(const CoreConfig(baseUrl: 'https://example.test'));
  test('new slots are independent; a move never overwrites another draft', () {
    final store = ChatDraftStore(api);
    addTearDown(store.close);
    final general = store.get(null, null)..edit(const TextEditingValue(text: 'general'));
    final p = store.get(null, 'p')..edit(const TextEditingValue(text: 'p'));
    expect(store.moveNew(null, 'p'), isFalse);
    expect(store.get(null, 'p').value.text, 'p');
    expect(store.moveNew(null, 'q'), isTrue);
    expect(store.get(null, 'q'), same(general));
    expect(store.get(null, null).empty, isTrue);
    expect(store.get('p', null), isNot(same(p)));
    store.delete(null, 'p');
    expect(store.get(null, 'p').empty, isTrue);
  });
  for (final accepted in [true, false]) {
    test('first send, creation and an immediate edit (accepted=$accepted)', () {
      final store = ChatDraftStore(api);
      addTearDown(store.close);
      final draft = store.get(null, 'p');
      draft.submit('first');
      draft.edit(const TextEditingValue(text: 'second'));
      store.created(draft, 'c');
      draft.finish(accepted: accepted);
      expect(store.get(null, 'p').empty, isTrue);
      expect(store.get('c', null).value.text, accepted ? 'second' : 'first\nsecond');
      expect(draft.value.selection.extentOffset, draft.value.text.length);
    });
  }
  testWidgets('Enter submits the entire composing draft, including unfinished Hangul', (t) async {
    final session = Scenario.find('chat.new')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('en')),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    final composer = find.byType(TRChatComposer);
    await t.showKeyboard(find.descendant(of: composer, matching: find.byType(EditableText)));
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '안녕ㅎ',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      ),
    );
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(t.widget<TRChatComposer>(composer).controller!.text, isEmpty);
    expect(find.text('안녕ㅎ', findRichText: true), findsWidgets);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.desktop());
  for (final width in [390.0, 1280.0]) {
    testWidgets('router restores drafts, selection and failed send at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final session = Scenario.find('chat.new')!.create();
      addTearDown(session.dispose);
      await t.pumpWidget(
        LocaleScope(
          notifier: LocaleController.preview(const Locale('en')),
          child: UnumApp(session: session),
        ),
      );
      await t.pumpAndSettle();
      final finder = find.byType(TRChatComposer);
      final router = GoRouter.of(t.element(finder));
      TextEditingController input() => t.widget<TRChatComposer>(finder).controller!;
      const value = TextEditingValue(
        text: '한글 초안',
        selection: TextSelection(baseOffset: 3, extentOffset: 4),
        composing: TextRange(start: 3, end: 5),
      );
      input().value = value;
      router.go(Routes.conversation('demo'));
      await t.pumpAndSettle();
      expect(input().text, isEmpty);
      input().text = 'existing';
      final anchor = find.byType(TRFeedbackAnchor, skipOffstage: false);
      expect(find.ancestor(of: finder, matching: anchor), findsOneWidget);
      final composer = t.element(finder);
      router.go(Routes.settings);
      await t.pumpAndSettle();
      expect(anchor, findsNothing);
      router.go(Routes.conversation('demo'));
      await t.pumpAndSettle();
      expect(t.element(finder), same(composer));
      expect(anchor, findsOneWidget);
      expect(input().text, 'existing');
      router.go(Routes.chat);
      await t.pumpAndSettle();
      expect(input().value, value.copyWith(composing: TextRange.empty));
      router.go(Routes.conversation('demo'));
      await t.pumpAndSettle();
      expect(input().text, 'existing');
      session.backend.gate.arm(NextResult.serverError);
      input().clear();
      t.widget<TRChatComposer>(finder).onSend('existing');
      await t.pumpAndSettle();
      expect(input().text, 'existing');
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
