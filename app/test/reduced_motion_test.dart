import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/reply_fade.dart';
import 'package:unum_app/src/files/gallery_motion.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/widgets.dart';

Widget surface(bool reduced, Widget child) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: reduced),
    child: child,
  ),
);

void main() {
  testWidgets('wizard progress immediately paints the current step with reduced motion', (t) async {
    Future<void> show(int step, bool reduced) =>
        t.pumpWidget(surface(reduced, StepDots(current: step, total: 2)));
    Color? color() =>
        (t
                    .widget<DecoratedBox>(
                      find.descendant(of: find.byType(StepDots), matching: find.byType(DecoratedBox)).last,
                    )
                    .decoration
                as BoxDecoration)
            .color;
    await show(0, false);
    final inactive = color();
    await show(1, false);
    expect(color(), inactive);
    await show(1, true);
    expect(color(), isNot(inactive));
    await show(0, true);
    expect(color(), inactive);
  });

  testWidgets('reduced motion reveals already queued reply text without a new delta', (t) async {
    Future<void> show(bool reduced) => t.pumpWidget(
      surface(
        reduced,
        ReplyFade(
          added: reduced ? 0 : 5,
          child: Builder(builder: (context) => ReplyFade.paragraph(context, const Text('hello'))),
        ),
      ),
    );
    await show(false);
    expect(find.text('hello', findRichText: true), findsOneWidget);
    expect(t.widget<Text>(find.byType(Text)).data, isNull);
    await show(true);
    expect(t.widget<Text>(find.byType(Text)).data, 'hello');
  });

  testWidgets('enabling reduced motion settles a gallery transition but preserves direct drag', (t) async {
    final motion = GalleryMotion(t, [
      for (final name in ['a', 'b']) FileSource(name, () => throw StateError('unexpected read')),
    ], (_) {});
    addTearDown(motion.dispose);
    motion.select(0, 1, null);
    expect(motion.position.isAnimating, isTrue);
    motion.reduced = true;
    expect(motion.position.isAnimating, isFalse);
    expect(motion.position.value, 0);
    motion.begin();
    motion.drag(1, .4);
    motion.reduced = true;
    expect(motion.position.value, .4);
    motion.end(1, null, 0, 320);
    expect(motion.position.value, 0);
  });
}
