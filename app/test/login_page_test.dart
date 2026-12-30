import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/login_page.dart';
import 'package:unum_app/src/session.dart';

void main() {
  testWidgets('mixed login chooses a method before credentials and backs out one step at a time', (t) async {
    final session = DemoSession('auth.login', '/login', AppStage.login);
    addTearDown(session.dispose);
    var started = false;
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: LoginPage(
          config: session.config!,
          status: ServerStatus.fromJson({
            ...session.backend.status,
            'configured': true,
            'auth': {'mode': 'mixed', 'display_name': 'Example ID'},
          }),
          onSignedIn: (_) => fail('unexpected login'),
          onOidc: () => started = true,
        ),
      ),
    );
    await t.pumpAndSettle();
    final fields = find.byType(EditableText);
    final oidc = find.text('Continue with Example ID');
    final reset = find.widgetWithText(TRButton, 'Reset password');
    expect(fields, findsNothing);
    expect(reset, findsNothing);
    expect(oidc, findsOneWidget);
    await t.tap(find.text('Sign in with password'));
    await t.pumpAndSettle();
    expect(oidc, findsNothing);
    expect(fields, findsNWidgets(2));
    await t.enterText(fields.first, 'alex@example.test');
    await t.enterText(fields.last, 'demo-only');
    await t.tap(reset);
    await t.pumpAndSettle();
    expect(fields, findsNWidgets(3));
    expect(t.widget<EditableText>(fields.last).controller.text, isEmpty);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(fields, findsNWidgets(2));
    expect(t.widget<EditableText>(fields.first).controller.text, 'alex@example.test');
    await t.tap(find.text('Back'));
    await t.pumpAndSettle();
    expect(fields, findsNothing);
    await t.tap(oidc);
    expect(started, isTrue);
  });
}
