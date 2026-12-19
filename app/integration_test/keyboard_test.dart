// Run on unum_test with the on-screen keyboard enabled, not a mock TextInput.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the composer returns to the safe area after repeated IME dismissal', (t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        home: TRAppShell(
          main: TRAppShellMain(
            child: Column(
              children: [
                const Spacer(),
                TRChatComposer(onSend: (_) {}),
              ],
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    // Android can attach the input connection after the first Flutter frame.
    await t.binding.waitUntilFirstFrameRasterized;
    final composer = find.byType(TRChatComposer);
    double bottom() => t.getBottomLeft(composer).dy;
    final resting = bottom();
    for (var i = 0; i < 6; i++) {
      await t.tap(find.byType(EditableText));
      for (var frame = 0; frame < 60 && bottom() >= resting; frame++) {
        await t.pump(const Duration(milliseconds: 16));
        if (frame == 15 && bottom() == resting) await t.tap(find.byType(EditableText));
      }
      expect(bottom(), lessThan(resting), reason: 'The software keyboard must open');
      // Alternate interrupting the opening animation and a normal close.
      if (i.isEven) await t.pumpAndSettle();
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      for (var frame = 0; frame < 60 && bottom() != resting; frame++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      await t.pumpAndSettle();
      expect(t.view.viewInsets.bottom, 0);
      expect(bottom(), resting);
    }
  });
}
