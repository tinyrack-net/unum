import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

// Exercise the same painted text bounds with test fonts and native phone fonts.
void decisionLayoutTests() {
  for (final (locale, width, scale, request) in [
    (
      'ko',
      390.0,
      1.0,
      const ChoiceRequest(
        question: 'cua-driver(외부 앱이 관리하는 160KB 스킬 팩)도 Unum 스킬 라이브러리로 복사할까요?',
        options: ['빼기 — Cua Driver 앱이 관리하는 외부 팩이므로 제외', '포함 — cua-driver 문서 9개도 Unum 스킬로 복사'],
      ),
    ),
    (
      'ja',
      320.0,
      2.0,
      const ChoiceRequest(
        question: 'どのスキルをコピーしますか？',
        options: ['外部アプリが管理しているスキルを除外してコピーする', 'すべてのスキルを含めてコピーする\n（ドキュメントも含む）'],
      ),
    ),
    (
      'en',
      360.0,
      1.5,
      AccountChoiceRequest(
        origin: 'https://example.test',
        accounts: [
          for (final suffix in ['work', 'personal']) '${'member' * 12}+$suffix@example.test',
        ],
      ),
    ),
  ]) {
    testWidgets('complete decision labels at $width / $locale / $scale', (tester) async {
      final chosen = <int>[];
      // Constrain the fixture, not the native view: resizing the root on a
      // live phone can leave its semantics outside the physical viewport.
      await tester.pumpWidget(
        Center(
          child: SizedBox(
            width: width,
            height: 568,
            child: MaterialApp(
              locale: Locale(locale),
              supportedLocales: [Locale(locale)],
              localizationsDelegates: appDelegates,
              theme: TinyrackTheme.light(),
              home: MediaQuery(
                data: MediaQueryData(size: Size(width, 568), textScaler: TextScaler.linear(scale)),
                child: Scaffold(
                  body: SingleChildScrollView(
                    child: RequestCard(
                      id: 'decision',
                      request: request,
                      state: const RequestPending(),
                      responder: DecisionResponder(chosen),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final labels = request is ChoiceRequest ? request.options : (request as AccountChoiceRequest).accounts;
      final bounds = <Rect>[];
      for (final label in labels) {
        final text = find.text(label);
        final paragraph = tester.renderObject<RenderParagraph>(text);
        // The whole option row is the target; its ink must contain the label.
        final button = tester.getRect(find.ancestor(of: text, matching: find.byType(MouseRegion)).first);
        // Painted glyphs only: a space hanging at a wrap point is not drawn.
        final lines = [
          for (final word in RegExp(r'\S+').allMatches(label))
            ...paragraph.getBoxesForSelection(TextSelection(baseOffset: word.start, extentOffset: word.end)),
        ];
        expect(lines, isNotEmpty);
        expect(paragraph.didExceedMaxLines, isFalse);
        for (final line in lines) {
          final box = line.toRect().shift(tester.getTopLeft(text));
          expect(box.top, greaterThan(button.top), reason: label);
          expect(box.bottom, lessThan(button.bottom), reason: label);
          expect(box.left, greaterThanOrEqualTo(button.left));
          expect(box.right, lessThanOrEqualTo(button.right));
        }
        expect(bounds.any(button.overlaps), isFalse);
        bounds.add(button);
      }
      await tester.ensureVisible(find.text(labels.last));
      await tester.pumpAndSettle();
      await tester.tap(find.text(labels.last));
      expect(chosen, [1]);
    });
  }
}

class DecisionResponder implements RequestResponder {
  DecisionResponder(this.chosen);
  final List<int> chosen;

  @override
  void choose(String request, int option) => chosen.add(option);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}
