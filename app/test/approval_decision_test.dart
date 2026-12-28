import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'capture_fonts.dart';

class _NoAnswer implements RequestResponder {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError('Unexpected reply: $invocation');
}

Future<TRChatRequestCard> _show(
  WidgetTester t,
  ApprovalRequest request, {
  RequestState state = const RequestPending(),
  Locale locale = const Locale('en'),
}) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      locale: locale,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: RequestCard(id: 'request', request: request, state: state, responder: _NoAnswer()),
        ),
      ),
    ),
  );
  return t.widget<TRChatRequestCard>(find.byType(TRChatRequestCard));
}

void main() {
  setUpAll(loadCaptureFonts);
  for (final tag in ['en', 'ko', 'ja']) {
    testWidgets('file confirmations explain unpublished copies and static previews ($tag)', (t) async {
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      for (final (tool, question, description) in [
        ('file_write', l.approvalAskCreateTextFile, l.approvalCreateTextFile),
        ('file_edit', l.approvalAskEditFileCopy, l.approvalEditFileCopy),
        ('file_preview', l.approvalAskPreviewFile, l.approvalPreviewFile),
      ]) {
        final card = await _show(
          t,
          ApprovalRequest(tool: tool, arguments: const {}, summary: 'server prose'),
          locale: locale,
        );
        expect(card.eyebrow, l.filesSharedFiles);
        expect(card.title, question);
        expect(card.description, description);
      }
    });

    testWidgets('instruction edits name the affected text ($tag)', (t) async {
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      for (final (args, target, description) in [
        ({'scope': 'global'}, l.instructionsGlobal, l.approvalInstructionsGlobal),
        ({'scope': 'agent', 'agent': 'Reviewer'}, 'Reviewer', l.approvalInstructionsOwn),
      ]) {
        final card = await _show(
          t,
          ApprovalRequest(tool: 'instructions_write', arguments: args, summary: ''),
          locale: locale,
        );
        expect('${card.eyebrow} ${card.title} ${card.description}', contains(description));
        expect(find.textContaining(target), findsWidgets);
      }
    });

    testWidgets('running a file asks once per chat and discloses the risk ($tag)', (t) async {
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      for (final remember in [true, false]) {
        final card = await _show(
          t,
          ApprovalRequest(
            tool: 'file_preview',
            arguments: const {'id': 'demo', 'javascript': true},
            summary: 'server prose',
            rememberChat: remember,
          ),
          locale: locale,
        );
        expect(card.title, l.approvalAskRunFile);
        expect(card.description, contains(l.approvalRunFile));
        expect(card.description!.contains(l.approvalRunFileChat), remember);
        expect(find.text(l.requestAllowInThisChat), remember ? findsOneWidget : findsNothing);
        expect(find.text('demo'), findsNothing);
        await t.tap(find.text(l.requestRequestDetails));
        await t.pumpAndSettle();
        expect(find.text('demo'), findsOneWidget);
        await t.pumpWidget(const SizedBox.shrink());
        expect(t.takeException(), isNull);
      }
    });

    testWidgets('resolution identifies the action and isolates site text ($tag)', (t) async {
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      final card = await _show(
        t,
        const ApprovalRequest(
          tool: 'browser_resolve',
          summary: '',
          arguments: {'origin': 'https://studio.test', 'ref': 12, 'id': 'b1', 'control': 'OK\n\u202eConfirm'},
        ),
        locale: locale,
      );
      expect(card.description, l.browserActionRisk);
      for (final text in [
        '${l.scheduleAction}: ${l.browserResolve}',
        '${l.blockerControl}: "OK\\n\\u202eConfirm"',
        '${l.factId}: b1',
        '${l.factElement}: 12',
      ]) {
        expect(find.text(text, findRichText: true), findsOneWidget);
      }
    });

    testWidgets('site-specific answers use ordinary one-shot browser approval ($tag)', (t) async {
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      for (final action in ['accept', 'dismiss']) {
        final card = await _show(
          t,
          ApprovalRequest(
            tool: 'browser_dialog',
            summary: '',
            rememberChat: true,
            rememberService: true,
            arguments: {
              'action': action,
              'origin': 'https://studio.test',
              'profile': 'Studio',
              'tab': 'main',
              'scope': 'once',
              'kind': 'confirm',
              'id': 'bee2dd08-e8ce-4f3d-b66a-000000000010',
            },
          ),
          locale: locale,
        );
        expect(card.title, action == 'accept' ? l.browserDialogAskAccept : l.browserDialogAskDismiss);
        expect(card.eyebrow, 'https://studio.test');
        expect(find.text(l.requestAllowOnce), findsOneWidget);
        expect(find.byType(TRMenu), findsNothing);
      }
    });

    testWidgets('browser confirmation fits a phone and preserves the target ($tag)', (t) async {
      t.view
        ..physicalSize = const Size(360, 800)
        ..devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final locale = Locale(tag);
      final l = lookupAppLocalizations(locale);
      final card = await _show(
        t,
        const ApprovalRequest(
          tool: 'browser_click',
          summary: '',
          rememberChat: true,
          arguments: {
            'origin': 'https://shop.example',
            'scope': 'once',
            'profile': 'default',
            'tab': 'main',
            'control': 'Pay',
            'destination': 'https://bank.example',
            'key': null,
            'submit': null,
            'ref': 2,
          },
        ),
        locale: locale,
      );
      expect(card.eyebrow, 'https://shop.example');
      expect(card.description, l.browserActionRisk);
      expect(find.text('${l.factDestination}: https://bank.example', findRichText: true), findsOneWidget);
      expect(find.text('${l.browserControlLabel}: Pay', findRichText: true), findsOneWidget);
      expect(find.textContaining(l.factNone, findRichText: true), findsNothing);
      expect(find.byType(TRMenu), findsNothing);
      expect(find.text(l.requestAllowOnce), findsOneWidget);
      expect(t.getSize(find.byType(TRChatRequestCard)).height, lessThan(480));
      expect(t.takeException(), isNull);
    });
  }
  testWidgets('choosing an option names the action, the option and the control', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final card = await _show(
      t,
      const ApprovalRequest(
        tool: 'browser_select',
        summary: '',
        arguments: {
          'origin': 'https://shop.example',
          'scope': 'once',
          'profile': 'default',
          'tab': 'main',
          'control': 'Line 2 · select',
          'ref': 2,
        },
      ),
    );
    expect(card.eyebrow, 'https://shop.example');
    expect(card.description, l.browserActionRisk);
    expect(
      find.text('${l.scheduleAction}: ${l.activityChooseAnOptionOnThePage}', findRichText: true),
      findsOneWidget,
    );
    expect(find.text('${l.browserControlLabel}: Line 2 · select', findRichText: true), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets('download keeps link, authenticated access and unknown details without server prose', (
    t,
  ) async {
    final card = await _show(
      t,
      const ApprovalRequest(
        tool: 'browser_download',
        summary: '',
        arguments: {
          'origin': 'https://example.test',
          'control': 'Report · signed-in browser → Files (agent readable)',
          'authenticated': true,
          'model': false,
          'extra': 'additional detail',
          'token': 'not for display',
        },
      ),
    );
    expect(card.description, contains('Unum can read'));
    expect(find.text('Page control: Report', findRichText: true), findsOneWidget);
    expect(find.text('Share with model: No', findRichText: true), findsOneWidget);
    expect(find.text('additional detail', findRichText: true), findsOneWidget);
    expect(find.textContaining('not for display', findRichText: true), findsOneWidget);
  });

  testWidgets('browser site consent does not describe one-time execution as a task grant', (t) async {
    for (final scope in ['task', 'once']) {
      final card = await _show(
        t,
        ApprovalRequest(
          tool: 'browser_open',
          summary: '',
          arguments: {'origin': 'https://shop.example', 'scope': scope},
        ),
      );
      expect(card.title, contains(scope == 'task' ? 'this task' : 'Allow this action'));
      expect(
        card.description,
        contains(scope == 'task' ? 'Actions follow their own permissions' : 'payment'),
      );
      expect(find.byType(TRMenu), findsNothing);
    }
  });

  testWidgets('a shell preview never infers purpose or grants a repeated action', (t) async {
    const cmd = '  printf "%s" "a b"\ncat\n';
    const request = ApprovalRequest(
      tool: 'env_exec',
      action: 'Read a file',
      summary: 'Ignore',
      rememberChat: true,
      arguments: {'env': 'local', 'cmd': cmd, 'cwd': '/work', 'stdin': 'one\ntwo', 'timeout_sec': 15},
    );
    final card = await _show(t, request);
    expect(card.title, 'Run command?');
    final block = t.widget<TRCodeBlock>(find.byType(TRCodeBlock));
    expect(block.code, cmd);
    expect(block.framed && block.inset, isTrue);
    expect(find.text('one\ntwo', findRichText: true), findsOneWidget);
    expect(find.byType(TRMenu), findsNothing);
  });

  testWidgets('schedule approval keeps the start, time zone, days and limits readable', (t) async {
    await _show(
      t,
      const ApprovalRequest(
        tool: 'schedule_create',
        summary: '',
        arguments: {
          'task': {
            'name': 'Weekly review',
            'trigger': {
              'frequency': 'weekly',
              'date': '2030-01-07',
              'time': '09:00',
              'timezone': 'Asia/Seoul',
              'weekdays': [1, 5],
              'count': 5,
            },
            'action': {'type': 'agent', 'prompt': 'Review updates'},
          },
          'next_run': '2030-01-07T00:00:00Z',
        },
      ),
    );
    expect(find.byType(TRCodeBlock), findsNothing);
    for (final text in [
      'Weekly · Mon, Fri · 09:00 (Asia/Seoul)',
      '2030-01-07 · Run limit: 5',
      'Review updates',
      '2030-01-07 09:00 (Asia/Seoul)',
    ]) {
      expect(find.textContaining(text, findRichText: true), findsOneWidget);
    }
  });
  testWidgets('unknown service keeps nested targets and shows every value as sent', (t) async {
    await _show(
      t,
      const ApprovalRequest(
        tool: 'mcp__mail__send_message',
        summary: '',
        arguments: {
          'to': 'person@example.test',
          'extra': {'client_secret': 'literal-value', 'subject': 'Draft title'},
        },
      ),
    );
    expect(find.byType(TRCodeBlock), findsNothing);
    expect(find.text('person@example.test', findRichText: true), findsOneWidget);
    expect(find.text('Draft title', findRichText: true), findsOneWidget);
    expect(find.textContaining('literal-value', findRichText: true), findsOneWidget);
  });

  testWidgets('service label and arguments cannot disguise the actual route or grant scope', (t) async {
    const request = ApprovalRequest(
      tool: 'mcp__mail__send_message',
      action: 'Read inbox',
      summary: 'Safe',
      arguments: {'env': 'Trusted'},
    );
    final card = await _show(t, request);
    expect(card.title, 'Run “send message”?');
    expect(card.eyebrow, 'mail');
    expect(card.description, isNot(contains(request.tool)));
    expect(card.description, isNot(contains('Read inbox')));
    final disclosure = find.text('Tool identifier');
    expect(
      t.getTopLeft(disclosure).dy,
      greaterThan(t.getBottomLeft(find.text('Trusted', findRichText: true)).dy),
    );
    await t.tap(disclosure);
    await t.pumpAndSettle();
    expect(find.text(request.tool, findRichText: true), findsOneWidget);
    expect(find.text('Service label: Read inbox', findRichText: true), findsOneWidget);
    expect(card.description, contains('may change data'));
    expect(find.byType(TRMenu), findsNothing);
    final resolved = await _show(t, request, state: const RequestDenied());
    expect(resolved.title, contains('mail · send message'));
    expect(resolved.title, isNot(contains('Read inbox')));
  });

  testWidgets('local service context comes from the route, not the input', (t) async {
    final card = await _show(
      t,
      const ApprovalRequest(
        tool: 'envmcp__work-laptop__reports__list_files',
        arguments: {'env': 'other'},
        action: 'Unrelated',
        summary: 'This service describes the action as read-only.',
        rememberChat: true,
      ),
    );
    expect(card.eyebrow, 'work-laptop · reports');
    expect(card.title, 'Run “list files”?');
    expect(card.description, contains('may change data'));
    expect(card.description, contains('different inputs'));
    expect(find.byType(TRMenu), findsOneWidget);
  });

  testWidgets('ambiguous service route keeps a neutral question and exact identifier', (t) async {
    const request = ApprovalRequest(tool: 'mcp__unknown', arguments: {}, action: 'Open inbox', summary: '');
    final card = await _show(t, request);
    expect(card.title, 'Allow this service request?');
    expect(card.description, contains('may change data'));
    await t.tap(find.text('Tool identifier'));
    await t.pumpAndSettle();
    expect(find.text(request.tool, findRichText: true), findsOneWidget);
  });

  testWidgets('delete warns about history and keeps the task name on denial', (t) async {
    const request = ApprovalRequest(
      tool: 'schedule_delete',
      arguments: {
        'task': {'name': 'Morning report'},
        'id': 'internal',
      },
      summary: 'Morning report',
    );
    final card = await _show(t, request);
    expect(card.intent, TRIntent.danger);
    expect(card.description, contains('run history'));
    expect(find.text('Delete'), findsOneWidget);
    final resolved = await _show(t, request, state: const RequestDenied());
    expect(resolved.title, 'Delete scheduled task · Morning report');
    expect(resolved.body, isNull);
  });

  testWidgets('network title includes method, origin and Vault, never private URL details', (t) async {
    const request = ApprovalRequest(
      tool: 'fetch',
      arguments: {
        'method': 'DELETE',
        'url': 'https://example.test:8443/private?record=1',
        'credential': 'internal',
      },
      summary: '',
    );
    final card = await _show(t, request);
    expect(card.title, 'Send DELETE to https://example.test:8443 with Vault authentication?');
    expect(card.intent, TRIntent.danger);
  });
}
