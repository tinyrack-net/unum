import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/demo/fixtures.dart' show previewBytes;
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('image pinch, finger lift, reset and swipe', (t) async {
    final files = [
      for (final name in ['first.png', 'second.png']) FileSource.memory(name, previewBytes),
    ];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TRButton(
                onPressed: () => viewFile(context, files.first, gallery: files),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    final canvas = find.byType(InteractiveViewer);
    final center = t.getCenter(canvas);
    final controller = t.widget<InteractiveViewer>(canvas).transformationController!;
    final a = await t.startGesture(center - const Offset(24, 0));
    final b = await t.startGesture(center + const Offset(24, 0));
    for (var i = 0; i < 8; i++) {
      await a.moveBy(const Offset(-6, 0));
      await b.moveBy(const Offset(6, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(controller.value.getMaxScaleOnAxis(), closeTo(3, .05));
    await b.up();
    await a.moveBy(const Offset(-90, 0));
    await a.up();
    await t.pumpAndSettle();
    expect(find.text('first.png'), findsOneWidget);
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 80));
    await t.tapAt(center);
    await t.pumpAndSettle();
    expect(controller.value.isIdentity(), isTrue);
    // Cross the 30% swipe threshold on both phone and desktop viewports.
    await t.drag(canvas, Offset(-t.getSize(canvas).width * .35, 0));
    await t.pumpAndSettle();
    expect(find.text('second.png'), findsOneWidget);
    expect(t.widget<InteractiveViewer>(canvas).transformationController!.value.isIdentity(), isTrue);
  });
}
