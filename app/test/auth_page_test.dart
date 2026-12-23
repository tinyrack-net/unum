import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/login_page.dart';
import 'package:unum_app/src/pages/connect_page.dart';
import 'package:unum_app/src/pages/setup_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/pages/llm_fields.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

class _ExchangeSession extends AppSession {
  _ExchangeSession(this.api);

  @override
  final CoreApi api;
  String? receivedToken;

  @override
  Future<void> signedIn(String token) async {
    receivedToken = token;
  }
}

void main() {
  testWidgets('native approval survives a dropped connection and pending response', (tester) async {
    var calls = 0;
    final client = MockClient((_) async {
      return switch (++calls) {
        1 => throw http.ClientException('connection closed'),
        2 => http.Response('{"status":"pending"}', 200),
        _ => http.Response('{"status":"signed_in","token":"test-token"}', 200),
      };
    });
    final session = _ExchangeSession(CoreApi(config, client: client));
    final login = session.signInOidc(proof: {'transaction_id': 'test', 'verifier': 'test'});
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(session.receivedToken, isNull);
    await tester.pump(const Duration(seconds: 1));
    await login;
    expect(session.error, isNull, reason: 'exchange calls: $calls');
    expect(session.receivedToken, 'test-token');
    expect(calls, 3);
  });

  testWidgets('cancel browser approval without leaving the login route', (tester) async {
    final session = AppSession()
      ..config = config
      ..status = status(true, 'oidc')
      ..stage = AppStage.login
      ..confirmation = '1234ABCD';
    final router = buildRouter(session);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        routerConfig: router,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1234ABCD'), findsOneWidget);
    expect(find.text('Waiting for approval'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(session.confirmation, isNull);
    expect(find.text('1234ABCD'), findsNothing);
    expect(find.text('Waiting for approval'), findsNothing);
    expect(find.text('Continue with Example ID'), findsOneWidget);
  });

  testWidgets('system Back returns to password without losing setup input', (t) async {
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: SetupPage(
          config: config,
          status: status(false),
          localCode: 'test',
          onDone: (_) => fail('unexpected setup'),
        ),
      ),
    );
    final inputs = find.byType(EditableText);
    await t.enterText(inputs.first, 'test@example.test');
    for (final input in [inputs.at(1), inputs.last]) {
      await t.enterText(input, 'test-only');
    }
    await t.tap(find.text('Continue'));
    await t.pumpAndSettle();
    expect(find.text('Finish setup'), findsOneWidget);
    expect(await t.binding.handlePopRoute(), isTrue);
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(inputs.at(1)).controller.text, 'test-only');
  });

  test('server defaults are ready without loading models or toggling presets', () {
    final defaults = LlmDefaults.fromJson({
      'base_url': 'https://example.test/v1',
      'model': 'mock',
      'has_key': true,
      'presets': [
        {'id': 'custom', 'name': 'Custom', 'base_url': ''},
      ],
    });
    final draft = LlmFieldsController(baseUrl: defaults.baseUrl, model: defaults.model, serverHasKey: true);
    addTearDown(draft.dispose);
    final initial = draft.provider.toJson();
    expect(draft.useServerKey, isTrue);
    expect(draft.manual, isTrue);
    expect(draft.error, isNull);
    draft.select(defaults.presets.single, defaults);
    expect(draft.useServerKey, isFalse);
    draft.apiKey.text = 'mock-only';
    draft.select(null, defaults);
    expect(draft.provider.toJson(), initial);
    expect(draft.useServerKey, isTrue);
    expect(draft.manual, isTrue);
  });

  testWidgets('local and remote server submission exclude each other before rebuild', (t) async {
    int starts = 0, connects = 0;
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: ConnectPage(
          initialUrl: 'https://example.test',
          onLocal: () async {
            starts++;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          },
          onConnect: (_, _) async {
            connects++;
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(ConnectPage)).l10n;
    VoidCallback action(String name) =>
        t.widget<TRButton>(find.ancestor(of: find.text(name), matching: find.byType(TRButton))).onPressed!;
    final local = action(l.desktopStart);
    final remote = t.widgetList<TRButton>(find.byType(TRButton)).last.onPressed!;
    local();
    local();
    remote();
    await t.pump(const Duration(milliseconds: 130));
    await t.pumpAndSettle();
    expect((starts, connects), (1, 0));
    remote();
    await t.pumpAndSettle();
    expect(connects, 1);
  });
  testWidgets('failed server submission retains focus and input with keyboard open', (t) async {
    await t.binding.setSurfaceSize(const Size(390, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    addTearDown(t.view.resetViewInsets);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: ConnectPage(
          onConnect: (_, current) async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            if (current()) throw const ApiException(0, 'offline');
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final field = find.byType(EditableText);
    final node = t.widget<EditableText>(field).focusNode;
    final top = t.getTopLeft(field);
    expect(t.widget<TRTextField>(find.byType(TRTextField)).errorText, isNull);
    t.view.viewInsets = FakeViewPadding(bottom: 300 * t.view.devicePixelRatio);
    await t.pumpAndSettle();
    expect(t.getTopLeft(field), top);
    await t.enterText(field, 'https://example.test');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(node.hasFocus, isTrue);
    await t.pump(const Duration(milliseconds: 110));
    await t.pumpAndSettle();
    expect(node.hasFocus, isTrue);
    expect(t.testTextInput.isVisible, isTrue);
    expect(t.widget<EditableText>(field).controller.text, 'https://example.test');
    expect(find.textContaining('Could not reach Unum'), findsOneWidget);
    await t.enterText(field, 'https://example.org');
    await t.pumpAndSettle();
    expect(find.textContaining('Could not reach Unum'), findsNothing);
  });
  for (final mode in ['mixed', 'oidc']) {
    testWidgets('first $mode admin needs OIDC and code, not a local signup', (tester) async {
      final initial = status(false, mode);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: LoginPage(
            config: config,
            status: initial,
            onSignedIn: (_) => fail('unexpected login'),
            onOidc: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      expect(find.text('Continue with Example ID'), findsOneWidget);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: SetupPage(
            config: config,
            status: initial,
            setupTicket: 'mock',
            localCode: 'mock',
            onDone: (_) => fail('unexpected setup'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Finish setup'), findsOneWidget);
      expect(find.text('Email'), findsNothing);
      expect(find.text('Password'), findsNothing);
    });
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
      expect(find.byType(EditableText), mode == 'mixed' ? findsNWidgets(3) : findsNothing);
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
      final help = find.text('How do I find the code?');
      final code = find.byKey(const ValueKey('setup-code'));
      final rail = tester.getTopLeft(code).dx;
      expect(tester.widget<TRTextField>(code).help, isA<TRDisclosureButton>());
      expect(find.textContaining('server logs'), findsNothing);
      expect(find.ancestor(of: help, matching: find.byType(TRButton)), findsNothing);
      expect(tester.getTopLeft(help).dx, closeTo(rail, .01));
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect(find.textContaining('server logs'), findsOneWidget);
      expect(find.textContaining('Docker Compose'), findsOneWidget);
      expect(tester.getTopLeft(find.textContaining('Docker Compose')).dx, closeTo(rail, .01));
      expect(tester.getTopLeft(help).dx, closeTo(rail, .01));
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect(find.textContaining('Docker Compose'), findsNothing);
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
      await tester.enterText(find.byType(EditableText).first, 'test@example.test');
      final field = find.byType(EditableText).at(1);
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
