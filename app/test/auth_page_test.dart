import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/login_page.dart';
import 'package:unum_app/src/pages/setup_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

const config = CoreConfig(baseUrl: 'https://example.test');
ServerStatus status(bool configured, [String? mode]) => ServerStatus.fromJson({
  'name': 'Unum',
  'version': 'test',
  'configured': configured,
  'auth': {'mode': mode ?? 'password', 'display_name': 'Example ID'},
  'llm_defaults': {'presets': [], 'base_url': '', 'model': '', 'has_key': false},
});

void main() {
  for (final mode in ['mixed', 'oidc']) {
    testWidgets('login controls respect $mode', (tester) async {
      var started = false;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: LoginPage(
            config: config,
            status: status(true, mode),
            onSignedIn: (_) => fail('unexpected login'),
            onOidc: () => started = true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), mode == 'mixed' ? findsNWidgets(2) : findsNothing);
      await tester.tap(find.text('Continue with Example ID'));
      expect(started, isTrue);
    });
  }
  for (final width in [320.0, 1280.0]) {
    testWidgets('empty code feedback and help at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: SetupPage(
            config: config,
            status: status(false),
            onDone: (_) => fail('unexpected setup'),
            onChangeServer: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final submit = find.widgetWithText(TRButton, 'Continue');
      final before = tester.getRect(submit);
      final field = find.byType(EditableText);
      final input = tester.getRect(field);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text('Enter your setup code.'), findsOneWidget);
      expect(tester.getRect(submit), before);
      expect(tester.getRect(field), input);
      await tester.enterText(field, 'demo');
      await tester.pumpAndSettle();
      expect(find.text('Enter your setup code.'), findsNothing);
      await tester.tap(find.text('How do I find the code?'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Docker Compose'), findsOneWidget);
      expect(tester.widget<EditableText>(field).controller.text, 'demo');
    });
    testWidgets('sign in requires a password without moving controls at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.dark(),
          home: LoginPage(
            config: config,
            status: status(true),
            onSignedIn: (_) => fail('unexpected login'),
            onChangeServer: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final submit = find.widgetWithText(TRButton, 'Sign in');
      final before = tester.getRect(submit);
      final field = find.byType(EditableText).first;
      for (final value in ['example', '']) {
        await tester.enterText(field, value);
        await tester.pumpAndSettle();
        expect(tester.widget<TRButton>(submit).onPressed == null, value.isEmpty);
        expect(tester.getRect(submit), before);
        expect(tester.widget<EditableText>(field).obscureText, isTrue);
      }
    });
  }
}
