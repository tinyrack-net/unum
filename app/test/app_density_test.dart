import 'package:unum_app/src/control_sizes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';
import 'package:unum_app/src/widgets.dart';

void main() {
  for (final theme in [TinyrackTheme.light(), TinyrackTheme.dark()]) {
    testWidgets('connect form resizes without losing input (${theme.brightness})', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          localizationsDelegates: appDelegates,
          builder: (context, child) => AppDensity(child: child!),
          home: ConnectPage(onConnect: (_, _) async {}),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'https://example.org');
      for (final width in [320.0, 599.0, 600.0, 1280.0, 390.0]) {
        tester.view.physicalSize = Size(width, 720);
        await tester.pumpAndSettle();
        final phone = width < 600;
        final field = tester.widget<EditableText>(find.byType(EditableText));
        expect(field.controller.text, 'https://example.org');
        expect(field.style.fontSize, phone ? 16 : 14);
        expect(tester.getSize(find.byType(TRButton)).height, phone ? 48 : 40);
        final context = tester.element(find.byType(TRButton));
        expect(UnumSize.secondary(context), phone ? TRUiSize.xl : TRUiSize.md);
        expect(tester.takeException(), isNull);
      }
    });
  }
}
