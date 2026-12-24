import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer_controls.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/widgets.dart';

Widget surface(Widget child, {TRUiDensity density = TRUiDensity.comfortable}) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(
    body: TRUiDensityScope(
      density: density,
      child: SizedBox(width: 320, child: child),
    ),
  ),
);

void main() {
  final editor = find.byType(EditableText);
  for (final density in TRUiDensity.values) {
    testWidgets('search keeps editor and focus across loading at $density', (t) async {
      final controller = TextEditingController(text: 'needle');
      addTearDown(controller.dispose);
      final changes = <String>[];
      Future<void> show(bool loading) async {
        await t.pumpWidget(
          surface(
            SearchInput(
              controller: controller,
              placeholder: 'Search',
              onChanged: changes.add,
              loading: loading,
              showIcon: true,
            ),
            density: density,
          ),
        );
        await t.pump();
      }

      await show(false);
      expect(t.widget<TRTextField>(find.byType(TRTextField)).appearance, TRFieldAppearance.ghost);
      final initial = t.getRect(editor);
      await show(true);
      expect(find.byType(TRSpinner), findsOneWidget);
      expect(t.getRect(editor), initial);
      expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
      await show(false);
      expect(t.getRect(editor), initial);
      await t.tap(find.byIcon(LucideIcons.x));
      await t.pump();
      expect(changes, ['']);
      expect(controller.text, isEmpty);
    });
  }

  testWidgets('compact gallery leaves room for seek and commands', (t) async {
    var selected = -1;
    await t.pumpWidget(
      surface(
        ViewerScaffold(
          chrome: ViewerChrome(gallery: ViewerGallery(80, 120, (i) => selected = i, toggleFilmstrip: () {})),
          body: const SizedBox(),
          leading: [TRIconButton(icon: const Icon(LucideIcons.play), onPressed: () {}, label: 'Play')],
          middle: const Placeholder(),
          interactiveMiddle: true,
        ),
      ),
    );
    expect(
      t.getSize(find.byType(Placeholder)).width,
      greaterThanOrEqualTo(t.getSize(find.byIcon(LucideIcons.play)).width * 2),
    );
    await t.tap(find.byIcon(LucideIcons.ellipsis));
    await t.pumpAndSettle();
    await t.tap(find.text('Next file'));
    await t.pumpAndSettle();
    expect(selected, 81);
  });

  testWidgets('standard compact table keeps direct file navigation', (t) async {
    await t.pumpWidget(
      surface(
        ViewerScaffold(
          chrome: ViewerChrome(gallery: ViewerGallery(0, 6, (_) {}, toggleFilmstrip: () {})),
          body: const SizedBox(),
          middle: const Text('120 × 3', maxLines: 1),
          trailing: const [TRViewerReadout('1 / 2', reserve: '2 / 2')],
          actions: [TRViewerAction(label: 'Copy', icon: LucideIcons.copy, onPressed: () {})],
        ),
        density: TRUiDensity.standard,
      ),
    );
    expect(find.byIcon(LucideIcons.chevronRight).hitTestable(), findsOneWidget);
  });

  testWidgets('narrow find keeps text entry usable and handles keyboard navigation', (t) async {
    await t.pumpWidget(surface(const Focus(autofocus: true, child: TRViewerFrame(body: SizedBox()))));
    await t.pumpAndSettle();
    final moves = <int>[];
    var closed = false;
    await t.pumpWidget(
      surface(
        Focus(
          autofocus: true,
          child: TRViewerFrame(
            body: const SizedBox(),
            overlay: ViewerFindBar(
              changed: (_) {},
              close: () => closed = true,
              select: moves.add,
              index: 0,
              count: 10000,
              partial: true,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel("1 / 10000+"), findsOneWidget);
    expect(t.getSize(editor).width, greaterThanOrEqualTo(t.getSize(editor).height * 2));
    expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump();
    expect(moves, [1]);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pump();
    expect(moves, [1, 9999]);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(closed, isTrue);
  });

  testWidgets('page input takes focus from the active viewer and accepts Go', (t) async {
    final viewer = FocusNode();
    addTearDown(viewer.dispose);
    Future<void> show(Widget? overlay) async {
      await t.pumpWidget(
        surface(
          Focus(
            focusNode: viewer,
            autofocus: true,
            child: TRViewerFrame(body: const SizedBox(), overlay: overlay),
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    await show(null);
    expect(viewer.hasPrimaryFocus, isTrue);
    int? page;
    await show(ViewerPageField(count: 10, go: (v) => page = v, close: () {}));
    expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
    t.testTextInput.enterText('4');
    await t.pump();
    await t.testTextInput.receiveAction(TextInputAction.go);
    await t.pump();
    expect(page, 4);
    await show(null);
    expect(viewer.hasPrimaryFocus, isTrue);
  });
}
