import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/collection_viewport.dart';

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('one desktop scrollbar and no jump on continuation ($width)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 640);
      addTearDown(t.view.reset);
      var calls = 0;
      final built = <int>{};
      Widget pane(int count) => MaterialApp(
        theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.windows),
        home: Scaffold(
          body: CollectionViewport(
            insets: const EdgeInsets.all(16),
            maxWidth: 900,
            next: () => calls++,
            sliver: TRPreviewGrid.sliver(
              itemCount: count,
              itemBuilder: (_, i) {
                built.add(i);
                return SizedBox.expand(key: ValueKey(i));
              },
            ),
            footer: const Text('Continue'),
          ),
        ),
      );
      await t.pumpWidget(pane(10000));
      await t.pumpAndSettle();
      expect(calls, 0);
      expect(find.byType(Scrollable), findsOneWidget);
      expect(find.byType(Scrollbar), findsOneWidget);
      final position = t.state<ScrollableState>(find.byType(Scrollable)).position;
      final end = position.maxScrollExtent;
      position.jumpTo(end - 40);
      await t.pumpAndSettle();
      expect(calls, 1);
      final anchor = find.byKey(const ValueKey(9999));
      final rect = t.getRect(anchor);
      expect(built.length, lessThan(100));
      await t.pumpWidget(pane(10050));
      await t.pumpAndSettle();
      expect(position.pixels, end - 40);
      expect(position.maxScrollExtent, greaterThan(end));
      expect(t.getRect(anchor), rect);
      expect(calls, 1);
      expect(t.takeException(), isNull);
    });
  }
}
