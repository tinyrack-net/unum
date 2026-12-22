import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:unum_app/src/chat/request_card.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:unum_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'support/decision_layout.dart';

class _Responses implements RequestResponder {
  final replies = <String>[];
  final codes = <List<int>>[];

  @override
  void verify(String request, List<int> sealedCode) => codes.add(sealedCode);

  @override
  void dismiss(String request) => replies.add('dismiss:$request');

  @override
  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) =>
      replies.add(scope == ApprovalScope.once ? 'allow:$request' : '${scope.name}:$request');

  @override
  void deny(String request) => replies.add('deny:$request');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  final responses = _Responses();
  setUp(() {
    responses.replies.clear();
    responses.codes.clear();
  });

  testWidgets('browser help names only the site and cancel never returns control', (tester) async {
    final request = AgentRequest.fromJson({
      'kind': 'browser_help',
      'conversation': 'c',
      'origin': 'https://example.test',
      'public_key': nacl.PrivateKey.generate().publicKey.toList(),
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: RequestCard(
              id: 'help',
              request: request,
              state: const RequestPending(),
              responder: responses,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Continue on example.test yourself'), findsOneWidget);
    expect(find.textContaining('Only you can see this tab'), findsOneWidget);
    expect(find.text('Open browser'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    expect(responses.replies, ['dismiss:help']);
  });

  for (final skip in [true, false]) {
    testWidgets('verification rejects a setup key and only sends sealed codes (skip: $skip)', (tester) async {
      final key = nacl.PrivateKey.generate();
      final request = AgentRequest.fromJson({
        'kind': 'verification',
        'origin': 'https://example.test',
        'public_key': key.publicKey.toList(),
      });
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: RequestCard(
                id: 'verify',
                request: request,
                state: const RequestPending(),
                responder: responses,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Verification code'), findsOneWidget);
      expect(find.text('example.test'), findsOneWidget);
      expect(find.text('Used once, never saved.'), findsOneWidget);
      final field = find.byType(EditableText);
      expect(tester.widget<EditableText>(field).obscureText, isTrue);
      await tester.enterText(field, 'JBSWY3DPEHPK3PXP');
      await tester.tap(find.text('Verify'));
      await tester.pump();
      expect(responses.codes, isEmpty);
      await tester.enterText(field, '012 345');
      await tester.tap(find.text(skip ? 'Not now' : 'Verify'));
      await tester.pump();
      expect(tester.widget<EditableText>(field).controller.text, isEmpty);
      if (skip) {
        expect(responses.codes, isEmpty);
        expect(responses.replies, ['dismiss:verify']);
      } else {
        final ciphertext = Uint8List.fromList(responses.codes.single);
        expect(ciphertext.length, 54);
        expect(utf8.decode(nacl.SealedBox(key).decrypt(ciphertext)), '012345');
      }
    });
  }
  Widget approval(
    String tool,
    Map<String, Object> args, {
    RequestState state = const RequestPending(),
    Locale? locale,
  }) => MaterialApp(
    locale: locale,
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: appDelegates,
    theme: TinyrackTheme.light(),
    home: Scaffold(
      body: SingleChildScrollView(
        child: RequestCard(
          id: 'req',
          responder: responses,
          request: ApprovalRequest(tool: tool, arguments: args, summary: tool),
          state: state,
        ),
      ),
    ),
  );

  testWidgets('capsule save consents to execution of this version only', (t) async {
    await t.pumpWidget(approval('capsule_save', {'capsule': 'demo', 'revision': 1}));
    expect(find.textContaining('JavaScript'), findsOneWidget);
    await t.tap(find.text('Allow'));
    await t.pumpAndSettle();
    expect(responses.replies, ['capsule:req']);
  });
  testWidgets('pod capture discloses execution, egress and image sharing before one-time approval', (
    tester,
  ) async {
    for (final entry in {
      'en': ['unsaved source', 'empty temporary storage', 'JavaScript', 'internet', 'chat', 'model'],
      'ko': ['저장 전', '빈 임시 저장소', 'JavaScript', '외부로 전송', '대화', '모델'],
      'ja': ['保存前', '空の一時ストレージ', 'JavaScript', '外部に送信', 'チャット', 'モデル'],
    }.entries) {
      final locale = Locale(entry.key);
      final l = lookupAppLocalizations(locale);
      await tester.pumpWidget(
        approval('capsule_capture', {
          'files': {'public/app.js': 'exampleSource()'},
        }, locale: locale),
      );
      await tester.pumpAndSettle();
      expect(find.text('${l.activityCaptureCapsule}?'), findsOneWidget);
      expect(find.text(l.approvalCapsuleCapture), findsOneWidget);
      for (final phrase in entry.value) {
        expect(l.approvalCapsuleCapture, contains(phrase));
      }
      expect(find.textContaining('exampleSource'), findsWidgets);
      expect(find.byType(TRMenu), findsNothing);
      await tester.pumpWidget(approval('capsule_capture', {'capture_device': 'Studio PC'}, locale: locale));
      await tester.pumpAndSettle();
      expect(
        find.text('${l.approvalCaptureDevice('Studio PC')} ${l.approvalCapsuleCapture}'),
        findsOneWidget,
      );
      expect(find.byType(TRMenu), findsNothing);
    }
  });

  testWidgets('localized runtime approval keeps file and HTTPS scope', (tester) async {
    for (final tag in ['ko', 'ja']) {
      await tester.pumpWidget(
        approval('runtime_run', {
          'script': {
            'fetch': [
              {'url': 'https://example.test'},
            ],
            'write': ['report.txt'],
          },
        }, locale: Locale(tag)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('example.test'), findsWidgets);
      expect(find.textContaining('report.txt'), findsWidgets);
    }
  });

  testWidgets('approval menu sends a scoped answer only when chosen', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: RequestCard(
            id: 'req',
            responder: responses,
            state: const RequestPending(),
            request: AgentRequest.fromJson({
              'kind': 'approval',
              'tool': 'mcp__calendar__list',
              'action': 'Calendar · list',
              'summary': 'Read calendar',
              'arguments': <String, dynamic>{},
              'remember_chat': true,
              'remember_service': true,
            }),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Allow once'), findsOneWidget);
    await tester.tap(find.byType(TRMenu));
    await tester.pumpAndSettle();
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Allow this action in this chat'));
    await tester.pumpAndSettle();
    expect(responses.replies, ['chat:req']);
  });

  testWidgets('reviewing a command does not grant permission', (tester) async {
    const args = {'env': 'sandbox-1', 'cmd': 'echo test'};
    await tester.pumpWidget(approval('env_exec', args));
    expect(find.text('Run command on sandbox-1?'), findsOneWidget);
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, contains('echo test'));
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Deny'));
    expect(responses.replies, ['deny:req']);
    await tester.pumpWidget(approval('env_exec', args, state: const RequestDenied()));
    await tester.pumpAndSettle();
    expect(find.text('Allow'), findsNothing);
    expect(find.textContaining('Denied'), findsOneWidget);
  });

  testWidgets('command preview preserves all lines, cwd and stdin before approval', (tester) async {
    final cmd = '${'echo test\n' * 15}echo last';
    final args = {'env': 'linux', 'cmd': cmd};
    await tester.pumpWidget(approval('env_exec', args));
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, cmd);
    await tester.pumpWidget(approval('env_exec', {...args, 'cwd': '/workspace', 'stdin': 'example'}));
    final preview = tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code;
    expect(preview, contains('echo last'));
    expect(preview, contains('/workspace'));
    expect(preview, contains('example'));
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Allow'));
    expect(responses.replies, ['allow:req']);
  });

  testWidgets('sign-in form shows the site and a short vault line, no explanation', (tester) async {
    final request = AgentRequest.fromJson({
      'kind': 'credential',
      'name': 'Google',
      'origin': 'https://accounts.google.com',
      'secret_kind': 'login',
      'sign_in': true,
      'fields': [
        {'name': 'username', 'label': 'Username or email'},
        {'name': 'password', 'label': 'Password', 'secret': true},
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: RequestCard(
              id: 'c',
              request: request,
              state: const RequestPending(),
              responder: responses,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Sign in to Google'), findsOneWidget);
    expect(find.text('accounts.google.com'), findsOneWidget);
    expect(find.text('Stored safely in Vault.'), findsOneWidget);
    expect(find.byType(EditableText), findsNWidgets(2));
  });

  decisionLayoutTests();

  testWidgets('account choice lists the saved sign-ins and answers with the index', (tester) async {
    final request = AgentRequest.fromJson({
      'kind': 'account_choice',
      'origin': 'https://example.test',
      'accounts': ['Work', 'Personal'],
    });
    final chosen = <int>[];
    final responder = DecisionResponder(chosen);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: RequestCard(id: 'a', request: request, state: const RequestPending(), responder: responder),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Choose an account'), findsOneWidget);
    await tester.tap(find.text('Personal'));
    expect(chosen, [1]);
  });
}
