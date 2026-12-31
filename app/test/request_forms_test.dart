import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

class _Responder implements RequestResponder {
  final replies = <String>[];

  @override
  void submitCredential(String request, Map<String, String> fields) => replies.add('saved:$request');

  @override
  void linkDone(String request) => replies.add('done:$request');

  @override
  void dismiss(String request) => replies.add('dismiss:$request');

  @override
  void submitForm(String request, Map<String, Object?> values) {
    expect(values, {'Count': 2, 'Rate': 1.5});
    replies.add('form:$request');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(invocation.memberName.toString());
}

Future<void> _show(WidgetTester tester, _Responder responder, AgentRequest request, {String id = 'a'}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: RequestCard(id: id, request: request, state: const RequestPending(), responder: responder),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('service forms align interactive rows and paired actions', (t) async {
    await t.binding.setSurfaceSize(const Size(320, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await _show(
      t,
      _Responder(),
      const McpFormRequest(
        server: 'Calendar',
        message: 'Where?',
        fields: [
          FormFieldSpec(
            name: 'calendar',
            label: 'Calendar',
            description: null,
            kind: 'choice',
            required: true,
            options: [('work', 'Work')],
            defaultValue: null,
          ),
          FormFieldSpec(
            name: 'notify',
            label: 'Notify',
            description: null,
            kind: 'boolean',
            required: true,
            options: [],
            defaultValue: false,
          ),
        ],
      ),
    );
    final title = t.getRect(find.text('Where?'));
    final choice = t.getRect(find.text('Calendar'));
    final toggle = t.getRect(find.text('Notify'));
    expect(choice.left, title.left);
    expect(toggle.left, title.left);
    await t.tap(find.text('Notify'));
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isTrue);
    final decline = find.widgetWithText(TRButton, 'Decline');
    final send = find.widgetWithText(TRButton, 'Send');
    expect(t.widget<TRButton>(decline).appearance, TRAppearance.ghost);
    expect(t.widget<TRButton>(send).appearance, TRAppearance.solid);
    expect(t.getRect(decline).center.dy, t.getRect(send).center.dy);
    // A ghost action aligns its label, not its transparent edge, with the text.
    expect(t.getRect(find.text('Decline')).left, moreOrLessEquals(title.left, epsilon: .5));
  });

  const link = McpLinkRequest(
    server: 'Docs',
    message: 'Review the page',
    url: 'https://docs.test:9443/path?detail=hidden',
  );
  const channel = MethodChannel('plugins.flutter.io/url_launcher');

  testWidgets('external launch requires a tap and a separate acknowledgement, even after retry', (
    tester,
  ) async {
    final responder = _Responder();
    var calls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'launch');
      calls++;
      if (calls == 2) throw PlatformException(code: 'failed', message: link.url);
      return calls > 2;
    });
    await _show(tester, responder, link);
    expect(calls, 0);
    expect(find.text('https://docs.test:9443'), findsOneWidget);
    final done = find.text("I'm done");
    for (var attempt = 1; attempt <= 3; attempt++) {
      expect(done, findsNothing);
      await tester.tap(find.text('Open page'));
      await tester.pumpAndSettle();
      expect(calls, attempt);
      expect(find.textContaining('detail=hidden'), findsNothing);
      expect(responder.replies, isEmpty);
    }
    await tester.tap(done);
    expect(responder.replies, ['done:a']);
  });

  testWidgets('a previous launch cannot confirm a replacement request', (tester) async {
    final responder = _Responder();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => true);
    await _show(tester, responder, link);
    await tester.tap(find.text('Open page'));
    await tester.pumpAndSettle();
    expect(find.text("I'm done"), findsOneWidget);
    await _show(tester, responder, link, id: 'b');
    expect(find.text("I'm done"), findsNothing);
    await tester.tap(find.text('Decline'));
    expect(responder.replies, ['dismiss:b']);
  });

  for (final origin in [
    'tls://mail.example.com:993',
    'tls://mail.example.com',
    'tls://mail.example.com:993/path',
  ]) {
    testWidgets('credential destination: $origin', (tester) async {
      final responder = _Responder();
      await _show(
        tester,
        responder,
        CredentialRequest(
          name: 'Inbox',
          origins: [origin],
          signIn: false,
          secretKind: 'login',
          fields: const [CredentialField(name: 'username', label: 'User', secret: false, optional: false)],
        ),
      );
      final valid = origin.endsWith(':993');
      expect(find.text(origin), valid ? findsOneWidget : findsNothing);
      expect(find.textContaining('Only proceed'), valid ? findsOneWidget : findsNothing);
      await tester.enterText(find.byType(EditableText), 'Example');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(responder.replies, valid ? ['saved:a'] : <String>[]);
    });
  }

  testWidgets('all destinations are disclosed before saving', (tester) async {
    await _show(
      tester,
      _Responder(),
      const CredentialRequest(
        name: 'Docs',
        origins: ['https://docs.test', 'tls://mail.example.com:993'],
        signIn: false,
        secretKind: 'api_token',
        fields: [CredentialField(name: 'token', label: 'Token', secret: true, optional: false)],
      ),
    );
    expect(find.textContaining('docs.test · tls://mail.example.com:993'), findsOneWidget);
  });
  testWidgets('credential errors clear independently without hiding the Vault notice', (tester) async {
    await _show(
      tester,
      _Responder(),
      const CredentialRequest(
        name: 'Docs',
        origins: ['https://docs.test'],
        signIn: false,
        secretKind: 'login',
        fields: [
          CredentialField(name: 'username', label: 'User', secret: false, optional: false),
          CredentialField(name: 'password', label: 'Password', secret: true, optional: false),
        ],
      ),
    );
    await tester.tap(find.text('Save to Vault'));
    await tester.pumpAndSettle();
    expect(find.text('User is required.'), findsOneWidget);
    expect(find.text('Password is required.'), findsOneWidget);
    expect(find.text('Stored safely in Vault.'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, 'Example');
    await tester.pump();
    expect(find.text('User is required.'), findsNothing);
    expect(find.text('Password is required.'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).last).obscureText, isTrue);
  });

  testWidgets('blank token never reaches the API; destination omits query data', (tester) async {
    await _show(
      tester,
      _Responder(),
      McpConnectRequest(server: 'docs', title: 'Docs', url: link.url, auth: 'token'),
    );
    expect(find.text('https://docs.test:9443'), findsOneWidget);
    expect(find.textContaining('detail=hidden'), findsNothing);
    expect(tester.widget<EditableText>(find.byType(EditableText)).obscureText, isTrue);
    await tester.enterText(find.byType(EditableText), '   ');
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(find.text('Access token is required.'), findsOneWidget);
  });

  testWidgets('service numbers reject fractional integers and nonfinite values, then send typed values', (
    tester,
  ) async {
    final responder = _Responder();
    await _show(
      tester,
      responder,
      McpFormRequest(
        server: 'Docs',
        message: 'Set limits',
        fields: [
          for (final (label, kind) in [('Count', 'integer'), ('Rate', 'number')])
            FormFieldSpec(
              name: label,
              label: label,
              description: 'Help for $label',
              kind: kind,
              required: true,
              options: const [],
              defaultValue: null,
            ),
        ],
      ),
    );
    expect(find.text('Help for Rate'), findsOneWidget);
    final fields = find.byType(EditableText);
    await tester.enterText(fields.first, '1.5');
    await tester.enterText(fields.last, 'NaN');
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(responder.replies, isEmpty);
    expect(find.text('Count must be a whole number.'), findsOneWidget);
    expect(find.text('Rate must be a number.'), findsOneWidget);
    await tester.enterText(fields.first, '2');
    await tester.pump();
    expect(find.text('Count must be a whole number.'), findsNothing);
    expect(find.text('Rate must be a number.'), findsOneWidget);
    await tester.enterText(fields.last, '1.5');
    await tester.pump();
    await tester.tap(find.text('Send'));
    expect(responder.replies, ['form:a']);
  });
}
