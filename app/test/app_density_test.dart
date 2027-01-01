import 'package:unum_app/src/control_sizes.dart';
import 'package:unum_app/src/density_preferences.dart';
import 'package:unum_app/src/ui_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';
import 'package:unum_app/src/widgets.dart';

void main() {
  test('presentation follows input and available space, never the density override', () {
    for (final mode in DensityMode.values) {
      for (final touch in [false, true]) {
        for (final width in [
          390.0,
          599.0,
          600.0,
          767.0,
          768.0,
          839.0,
          840.0,
          844.0,
          1023.0,
          1024.0,
          1200.0,
        ]) {
          for (final height in [390.0, 599.0, 600.0, 844.0]) {
            final ui = AppUiPolicy(viewport: Size(width, height), touch: touch, mode: mode);
            final landscapePhone = touch && width > height && height < 600;
            expect(ui.shellBreakpoint, landscapePhone ? TRAppShellBreakpoint.lg : TRAppShellBreakpoint.sm);
            final drawer = width < (landscapePhone ? 1024 : 768);
            expect(ui.drawer, drawer);
            expect(
              ui.sidebarWidth,
              !drawer
                  ? TRMeasurements.sidebarCompactWidth
                  : width < 600
                  ? double.infinity
                  : 384,
            );
            expect(ui.useSheet, touch && width < 600 && height >= 600);
            expect(ui.comfortable, mode == DensityMode.auto ? touch : mode == DensityMode.comfortable);
          }
        }
      }
    }
  });
  for (final touch in [true, false]) {
    testWidgets('a density override preserves presentation, focus and drafts (touch: $touch)', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final preferences = DensityPreferences(null);
      addTearDown(preferences.dispose);
      await tester.pumpWidget(
        DensityPreferencesScope(
          notifier: preferences,
          child: MaterialApp(
            theme: TinyrackTheme.light().copyWith(
              platform: touch ? TargetPlatform.android : TargetPlatform.linux,
            ),
            localizationsDelegates: appDelegates,
            builder: (_, child) => AppDensity(child: child!),
            home: ConnectPage(onConnect: (_, _) async {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'https://example.org');
      for (final mode in [DensityMode.standard, DensityMode.comfortable, DensityMode.auto]) {
        await preferences.select(mode);
        await tester.pumpAndSettle();
        final field = tester.widget<EditableText>(find.byType(EditableText));
        expect(field.controller.text, 'https://example.org');
        expect(field.focusNode.hasFocus, isTrue);
        expect(
          field.style.fontSize,
          (mode == DensityMode.auto ? touch : mode == DensityMode.comfortable) ? 16 : 14,
        );
        final context = tester.element(find.byType(TRButton));
        expect(AppUiPolicy.of(context).useSheet, touch);
        expect(TRSelectPresentation.adaptive(context) is TRSelectSheetPresentation, touch);
        expect(tester.takeException(), isNull);
      }
    });
  }
  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ]) {
    for (final theme in [TinyrackTheme.light(), TinyrackTheme.dark()]) {
      testWidgets('connect form resizes without losing input ($platform ${theme.brightness})', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 640);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme.copyWith(platform: platform),
            localizationsDelegates: appDelegates,
            builder: (context, child) => AppDensity(child: child!),
            home: ConnectPage(onConnect: (_, _) async {}),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), 'https://example.org');
        for (final width in [320.0, 599.0, 600.0, 686.0, 800.0, 820.0, 1280.0, 390.0]) {
          tester.view.physicalSize = Size(width, 720);
          await tester.pumpAndSettle();
          final touch = platform == TargetPlatform.android || platform == TargetPlatform.iOS;
          final field = tester.widget<EditableText>(find.byType(EditableText));
          expect(field.controller.text, 'https://example.org');
          expect(field.style.fontSize, touch ? 16 : 14);
          expect(tester.getSize(find.byType(TRButton)).height, touch ? 48 : 40);
          final context = tester.element(find.byType(TRButton));
          expect(UnumSize.secondary(context), touch ? TRUiSize.xl : TRUiSize.md);
          expect(tester.takeException(), isNull);
        }
      });
    }
  }
}
