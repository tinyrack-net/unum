import 'package:agent_app/src/l10n/localization.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_app/src/chat/request_card.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:agent_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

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

  testWidgets('browser help explains the task and cancel never returns control', (tester) async {
    final request = AgentRequest.fromJson({
      'kind': 'browser_help',
      'conversation': 'c',
      'origin': 'https://example.test',
      'reason': 'Choose your account.',
      'resume': 'Check the result.',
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
    expect(find.textContaining('https://example.test'), findsOneWidget);
    expect(find.textContaining('Check the result.'), findsOneWidget);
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
        'purpose': 'Read your invoices.',
        'public_key': key.publicKey.toList(),
        'retry': true,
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
      expect(find.textContaining('Read your invoices.'), findsOneWidget);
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

  testWidgets('localized runtime approval keeps scope and recording warnings', (tester) async {
    for (final (tag, warning) in [('ko', '대화에 기록됩니다'), ('ja', 'チャットに記録されます')]) {
      await tester.pumpWidget(
        approval('runtime_run', {
          'record_browser': true,
          'script': {
            'browser': {
              'origins': ['example.test'],
            },
            'write': ['report.txt'],
          },
        }, locale: Locale(tag)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(warning), findsOneWidget);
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

  testWidgets('reviewing a repair does not grant permission', (tester) async {
    const args = {'env': 'sandbox-1', 'level': 'kill_processes'};
    await tester.pumpWidget(approval('env_repair', args));
    expect(find.text('Stop agent processes on sandbox-1?'), findsOneWidget);
    await tester.tap(find.text('Request details'));
    await tester.pumpAndSettle();
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, contains('kill_processes'));
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Deny'));
    expect(responses.replies, ['deny:req']);
    await tester.pumpWidget(approval('env_repair', args, state: const RequestDenied()));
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
}
