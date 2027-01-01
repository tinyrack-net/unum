import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:unum_app/src/chat/chat_markdown.dart' show CopyIconButton;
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

  testWidgets('restored browser approval requests retention only after row layout', (t) async {
    final row = GlobalKey();
    final retained = <bool>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: ListView.builder(
            itemCount: 1,
            itemBuilder: (_, _) => NotificationListener<KeepAliveNotification>(
              onNotification: (_) {
                retained.add((row.currentContext!.findRenderObject()! as RenderBox).hasSize);
                return false;
              },
              child: SizedBox(
                key: row,
                child: RequestCard(
                  id: 'url',
                  request: const ApprovalRequest(
                    tool: 'browser_open',
                    arguments: {
                      'origin': 'https://example.test',
                      'scope': 'once',
                      'navigation': true,
                      'profile': 'Demo',
                      'tab': 'lookup',
                    },
                    summary: 'Open one URL',
                  ),
                  state: const RequestPending(),
                  responder: responses,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(retained, [true]);
    expect(t.getSize(find.byKey(row)).height, lessThan(600));
    await t.tap(find.text('Allow once'));
    expect(responses.replies, ['allow:url']);
  });

  testWidgets('scrolling retains pending answers but releases resolved cards', (tester) async {
    final scroll = ScrollController(initialScrollOffset: 3000);
    addTearDown(scroll.dispose);
    Future<void> showCard(RequestState state) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ListView.builder(
              controller: scroll,
              itemCount: 31,
              itemBuilder: (_, i) => i < 30
                  ? const SizedBox(height: 100)
                  : RequestCard(
                      id: 'draft',
                      request: const QuestionsRequest([
                        Question(question: 'Choose a project', options: ['Demo', 'Sandbox']),
                        Question(
                          question: 'Select platforms',
                          options: ['Desktop', 'Mobile'],
                          multiple: true,
                          other: true,
                        ),
                      ]),
                      state: state,
                      responder: responses,
                    ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await showCard(const RequestPending());
    await tester.tap(find.text('Demo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Desktop'));
    await tester.enterText(find.byType(EditableText), 'Tablet');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.byType(RequestCard).hitTestable(), findsNothing);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('Tablet'), findsOneWidget);
    expect(tester.widget<TRChatRequestOptions>(find.byType(TRChatRequestOptions)).selected, {0});
    await showCard(const RequestAnswered());
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.byType(RequestCard, skipOffstage: false), findsNothing);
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

  const change = <String, Object>{
    'capsule': 'demo',
    'revision': 1,
    'summary': 'Add a chart.',
    'follow_up_edits': true,
    'review': {
      'title': 'Budget',
      'comparison': true,
      'before': {'app.js': 'const oldValue = 1;', 'same.js': 'same'},
      'after': {'app.js': 'const newValue = 2;', 'same.js': 'same'},
    },
  };
  testWidgets('capsule save separates source inspection from approval and browser execution', (t) async {
    await t.pumpWidget(approval('capsule_save', change));
    expect(find.textContaining('Add a chart.'), findsOneWidget);
    expect(find.textContaining('follow-up edits'), findsOneWidget);
    expect(find.text('1 file changed'), findsOneWidget);
    expect(find.textContaining('capsule_save'), findsNothing);
    expect(find.textContaining('newValue'), findsNothing);
    expect(find.byType(TRCodeBlock), findsNothing);
    await t.tap(find.text('Review changes'));
    await t.pumpAndSettle();
    expect(find.text('const oldValue = 1;'), findsOneWidget);
    expect(find.text('const newValue = 2;'), findsOneWidget);
    expect(responses.replies, isEmpty);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.tap(find.text('Update'));
    await t.pumpAndSettle();
    expect(responses.replies, ['allow:req']);
  });
  testWidgets('resolved cards reopen their recorded sources without sending an answer', (t) async {
    for (final state in [const RequestApproved(), const RequestDenied()]) {
      await t.pumpWidget(approval('capsule_save', change, state: state));
      expect(find.text('Update'), findsNothing);
      await t.tap(find.text('Review changes'));
      await t.pumpAndSettle();
      expect(find.text('const newValue = 2;'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }
    expect(responses.replies, isEmpty);
  });
  testWidgets('deleted paths are visible even if the agent summary omits them', (t) async {
    await t.pumpWidget(
      approval('capsule_save', {
        ...change,
        'review': {
          'comparison': true,
          'before': {'gone.js': 'gone'},
          'after': {'new.js': 'test'},
        },
      }),
    );
    expect(find.textContaining('gone.js'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    expect(responses.replies, ['deny:req']);
  });
  testWidgets('capsule runtime shows actual access without a raw payload', (t) async {
    await t.pumpWidget(
      approval('runtime_run', {
        'capsule': 'demo',
        'script': {
          'fetch': [
            {
              'url': 'https://example.test/path',
              'methods': ['POST'],
              'credential': 'credential-id',
            },
          ],
          'write': ['report.txt'],
          'calls': ['env_exec'],
        },
      }),
    );
    for (final part in ['Send data externally', 'example.test', 'report.txt', 'Vault', 'Run command']) {
      expect(find.textContaining(part), findsWidgets);
    }
    expect(find.byType(TRCodeBlock), findsNothing);
    expect(find.textContaining('credential-id'), findsNothing);
    expect(find.text('Full source is unavailable.'), findsOneWidget);
  });
  testWidgets('capture discloses execution, egress and image sharing without showing source', (tester) async {
    for (final entry in {
      'en': ['temporary data', 'online', 'chat', 'model'],
      'ko': ['임시 데이터', '외부로 전송', '대화', '모델'],
      'ja': ['一時データ', '外部に送信', 'チャット', 'モデル'],
    }.entries) {
      final locale = Locale(entry.key);
      final l = lookupAppLocalizations(locale);
      await tester.pumpWidget(
        approval('capsule_capture', {
          'files': {'public/app.js': 'exampleSource()'},
          'capture_device': 'Studio PC',
        }, locale: locale),
      );
      await tester.pumpAndSettle();
      expect(find.text(l.reviewCapture), findsOneWidget);
      expect(find.textContaining('Studio PC'), findsOneWidget);
      for (final phrase in entry.value) {
        expect(find.textContaining(phrase), findsOneWidget);
      }
      expect(find.textContaining('exampleSource'), findsNothing);
      expect(find.text(l.reviewShowCode), findsOneWidget);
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
    await tester.tap(find.descendant(of: find.byType(TRMenu), matching: find.byType(TRButton)).last);
    await tester.pumpAndSettle();
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Allow this action in this chat'));
    await tester.pumpAndSettle();
    expect(responses.replies, ['chat:req']);
  });

  for (final (tool, subject, label, always) in [
    ('time_now', {'kind': 'agent', 'id': 'a', 'name': 'Planner'}, 'Agent: Planner', 'Always allow this tool'),
    ('time_now', {'kind': 'capsule', 'id': 'clock'}, 'Capsule: clock', 'Always allow this tool'),
    ('fetch', {'kind': 'capsule', 'id': 'weather'}, 'Capsule: weather', 'Always allow this destination'),
  ]) {
    testWidgets('$label limits the always option to the advertised scope', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: RequestCard(
                id: 'req',
                responder: responses,
                state: const RequestPending(),
                request: AgentRequest.fromJson({
                  'kind': 'approval',
                  'tool': tool,
                  'subject': subject,
                  'summary': '',
                  'arguments': {
                    'capsule': 'untrusted',
                    if (tool == 'fetch') 'origin': 'https://weather.test',
                  },
                  'remember_chat': true,
                  'remember_tool': true,
                }),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final card = tester.widget<TRChatRequestCard>(find.byType(TRChatRequestCard));
      expect(card.eyebrow, label);
      if (tool == 'fetch') expect(card.description, contains('including writes'));
      expect(find.text('Allow once'), findsOneWidget);
      expect(find.text('Deny'), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(TRMenu), matching: find.byType(TRButton)).last);
      await tester.pumpAndSettle();
      expect(responses.replies, isEmpty);
      await tester.tap(find.text(always));
      await tester.pumpAndSettle();
      expect(responses.replies, ['tool:req']);
    });
  }

  testWidgets('reviewing a command does not grant permission', (tester) async {
    const args = {'env': 'studio-1', 'cmd': 'echo test'};
    await tester.pumpWidget(approval('env_exec', args));
    expect(find.text('Run command?'), findsOneWidget);
    expect(find.text('studio-1'), findsOneWidget);
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, contains('echo test'));
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Deny'));
    expect(responses.replies, ['deny:req']);
    await tester.pumpWidget(approval('env_exec', args, state: const RequestDenied()));
    await tester.pumpAndSettle();
    expect(find.text('Run once'), findsNothing);
    expect(find.textContaining('Denied'), findsOneWidget);
  });

  testWidgets('command preview preserves all lines, cwd and stdin before approval', (tester) async {
    final cmd = '${'echo test\n' * 15}echo last';
    final args = {'env': 'linux', 'cmd': cmd};
    await tester.pumpWidget(approval('env_exec', args));
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, cmd);
    await tester.pumpWidget(approval('env_exec', {...args, 'cwd': '/home/alex', 'stdin': 'example'}));
    final preview = tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code;
    expect(preview, cmd);
    expect(find.text('/home/alex', findRichText: true), findsOneWidget);
    expect(find.text('example', findRichText: true), findsOneWidget);
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, cmd);
    expect(responses.replies, isEmpty);
    await tester.tap(find.text('Run once'));
    expect(responses.replies, ['allow:req']);
  });

  testWidgets('sign-in form shows the site and a short vault line, no explanation', (tester) async {
    final request = AgentRequest.fromJson({
      'kind': 'credential',
      'name': 'Google',
      'origins': ['https://accounts.google.com'],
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
    final fields = find.byType(EditableText);
    await tester.enterText(fields.first, 'example');
    await tester.tap(find.text('Save & fill'));
    await tester.pumpAndSettle();
    expect(find.text('Password is required.'), findsOneWidget);
    expect(tester.widget<EditableText>(fields.last).focusNode.hasFocus, isTrue);
    await tester.enterText(fields.last, 'example');
    await tester.pump();
    expect(find.text('Password is required.'), findsNothing);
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

  group('several questions', () {
    final request = AgentRequest.fromJson({
      'kind': 'questions',
      'questions': [
        {
          'question': 'Which emails?',
          'options': ['Shopping', 'News'],
          'multiple': true,
          'other': true,
        },
        {
          'question': 'Deliver how?',
          'options': ['Chat', 'Email'],
        },
        {'question': 'Anything else?', 'other': true},
      ],
    }) as QuestionsRequest;

    Future<_Answers> pump(
      WidgetTester tester, {
      RequestState state = const RequestPending(),
      QuestionsRequest? questions,
    }) async {
      final answers = _Answers();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: RequestCard(id: 'q', request: questions ?? request, state: state, responder: answers),
            ),
          ),
        ),
      );
      return answers;
    }

    testWidgets('explicit steps send once in order, including an empty final answer', (tester) async {
      final answers = await pump(tester);
      expect(find.text('Which emails?'), findsOneWidget);
      expect(find.text('Deliver how?'), findsNothing);
      expect(find.text('1 of 3'), findsOneWidget);
      expect(find.byType(TRChatRequestSteps), findsNothing);
      expect(find.text('Previous'), findsNothing);
      // Several options plus a typed answer; Next waits for an answer.
      final next = find.widgetWithText(TRButton, 'Next');
      expect(tester.widget<TRButton>(next).onPressed, isNull);
      await tester.tap(find.text('News'));
      await tester.tap(find.text('Shopping'));
      await tester.enterText(find.byType(EditableText), 'Bills');
      await tester.pump();
      await tester.tap(next);
      await tester.pump();
      expect(find.text('2 of 3'), findsOneWidget);
      expect(find.text('Deliver how?'), findsOneWidget);
      await tester.tap(find.text('Email'));
      await tester.pump();
      expect(find.text('Deliver how?'), findsOneWidget);
      await tester.tap(find.text('Email'));
      await tester.pump();
      expect(find.text('Skip'), findsOneWidget);
      await tester.tap(find.text('Email'));
      await tester.pump();
      await tester.tap(next);
      await tester.pump();
      expect(find.text('Anything else?'), findsOneWidget);
      await tester.tap(find.text('Previous'));
      await tester.pump();
      expect(find.text('Deliver how?'), findsOneWidget);
      await tester.tap(find.text('Chat'));
      await tester.pump();
      await tester.tap(next);
      await tester.pump();
      expect(find.text('3 of 3'), findsOneWidget);
      expect(find.text('Skip'), findsNothing);
      expect(find.text('Skip and send'), findsNothing);
      expect(
        tester.getRect(find.widgetWithText(TRButton, 'Send')).height,
        tester.getRect(find.widgetWithText(TRButton, 'Previous')).height,
      );
      expect(answers.sent, isEmpty);
      await tester.tap(find.text('Send'));
      await tester.pump();
      expect(answers.sent, hasLength(1));
      final sent = answers.sent.single;
      expect(
        [for (final a in sent) a.toJson()],
        [
          {
            'selected': [0, 1],
            'other': 'Bills',
          },
          {
            'selected': [0],
          },
          {'selected': <int>[]},
        ],
      );
      expect(answers.dismissed, isEmpty);
    });

    testWidgets('Enter commits composing Korean and advances exactly one step', (tester) async {
      final answers = await pump(tester);
      await tester.tap(find.text('News'));
      await tester.showKeyboard(find.byType(EditableText));
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '소식',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 1, end: 2),
        ),
      );
      await tester.pump();
      final options = tester.widget<TRChatRequestOptions>(find.byType(TRChatRequestOptions));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Deliver how?'), findsOneWidget);
      expect(options.otherController!.value.composing, TextRange.empty);
      expect(answers.sent, isEmpty);
      await tester.tap(find.text('Email'));
      await tester.pump();
      await tester.tap(find.text('Next'));
      await tester.pump();
      await tester.enterText(find.byType(EditableText), '끝');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(answers.sent.single.first.other, '소식');
      expect(answers.sent.single.first.selected, [1]);
      expect(answers.sent.single.last.other, '끝');
    });

    testWidgets('Done ignores whitespace and sends a single typed answer once', (tester) async {
      final answers = await pump(
        tester,
        questions: const QuestionsRequest([
          Question(question: 'Tea?', options: ['Tea'], other: true),
        ]),
      );
      await tester.enterText(find.byType(EditableText), '  ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(answers.sent, isEmpty);
      await tester.enterText(find.byType(EditableText), ' Water ');
      final options = tester.widget<TRChatRequestOptions>(find.byType(TRChatRequestOptions));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      options.onOtherSubmitted!(' Water ');
      await tester.pump();
      expect(answers.sent.single.single.other, 'Water');
    });

    testWidgets('skipped steps stay editable and Next never jumps past a saved draft', (tester) async {
      final answers = await pump(tester);
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pump();
      }

      await tap('Shopping');
      await tap('Skip');
      await tap('Email');
      await tap('Next');
      await tester.enterText(find.byType(EditableText), 'No ads');
      await tester.pump();
      expect(answers.sent, isEmpty);
      await tap('Previous');
      await tap('Previous');
      expect(tester.widget<TRChatRequestOptions>(find.byType(TRChatRequestOptions)).selected, isEmpty);
      await tap('News');
      await tap('Next');
      expect(find.text('Deliver how?'), findsOneWidget);
      await tap('Next');
      expect(find.text('No ads'), findsOneWidget);
      expect(answers.sent, isEmpty);
      await tap('Send');
      final sent = answers.sent.single;
      expect(sent.first.selected, [1]);
      expect(sent[1].selected, [1]);
      expect(sent.last.other, 'No ads');
    });

    testWidgets('one nonlegacy choice waits for Send and replaces a typed answer', (tester) async {
      final answers = await pump(
        tester,
        questions: const QuestionsRequest([
          Question(question: 'Tea?', options: ['Tea', 'Coffee'], other: true),
        ]),
      );
      expect(find.text('1 of 1'), findsNothing);
      await tester.enterText(find.byType(EditableText), 'Water');
      await tester.pump();
      await tester.tap(find.text('Coffee'));
      await tester.pump();
      expect(answers.sent, isEmpty);
      expect(find.text('Water'), findsNothing);
      final send = tester.widget<TRButton>(find.widgetWithText(TRButton, 'Send')).onPressed!;
      send();
      send();
      expect(answers.sent.single.single.selected, [1]);
      expect(answers.sent.single.single.other, isNull);
    });

    testWidgets('answered questions expand in order without input controls', (tester) async {
      await pump(
        tester,
        state: RequestState.fromJson({
          'state': 'replied',
          'answers': [
            {
              'selected': [1],
              'other': 'Bills',
            },
            {'selected': <int>[]},
            {'selected': <int>[], 'other': 'No ads'},
          ],
        }),
      );
      await tester.tap(find.text('3 questions · Answered'));
      await tester.pumpAndSettle();
      final labels = ['Which emails?', 'News, Bills', 'Deliver how?', 'Skipped', 'Anything else?', 'No ads'];
      final positions = labels.map((label) => tester.getTopLeft(find.text(label)).dy).toList();
      expect(positions, orderedEquals(positions.toList()..sort()));
      expect(find.byType(TRChatRequestOptions), findsNothing);
      expect(find.byType(TRButton), findsNothing);
    });

    testWidgets('incomplete historical replies never reopen the form', (tester) async {
      await pump(tester, state: const RequestReplied([]));
      expect(find.text('3 questions · Answered'), findsOneWidget);
      expect(find.byType(TRDisclosureButton), findsNothing);
      expect(find.byType(TRChatRequestOptions), findsNothing);
      expect(find.byType(TRButton), findsNothing);
    });

    testWidgets('a plain question still answers on the first tap', (tester) async {
      final answers = _Answers();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: RequestCard(
              id: 'c',
              request: const ChoiceRequest(question: 'Tea?', options: ['Tea', 'Coffee']),
              state: const RequestPending(),
              responder: answers,
            ),
          ),
        ),
      );
      expect(find.byType(TRChatRequestSteps), findsNothing);
      expect(find.widgetWithText(TRButton, 'Next'), findsNothing);
      await tester.tap(find.text('Coffee'));
      expect(answers.chosen, [1]);
      await tester.pump();
      await tester.tap(find.text('Tea'));
      expect(answers.chosen, [1], reason: 'answers once');
    });
  });
}

class _Answers implements RequestResponder {
  final sent = <List<QuestionAnswer>>[];
  final chosen = <int>[];
  final dismissed = <String>[];

  @override
  void answer(String request, List<QuestionAnswer> answers) => sent.add(answers);
  @override
  void choose(String request, int option) => chosen.add(option);
  @override
  void dismiss(String request) => dismissed.add(request);
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}
