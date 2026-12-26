import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }

  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  final calls = <(String, String)>[];
  final response = Completer<void>();

  McpServerInfo get server => McpServerInfo.fromJson({
    'id': 'service',
    'name': 'example',
    'title': 'Example',
    'url': 'https://example.test/mcp',
    'auth': 'token',
    'enabled': true,
    'source': 'user',
    'status': response.isCompleted ? 'connected' : 'needs_auth',
    'tools': [],
  });

  @override
  Future<List<EnvInfo>> envs() async => [];

  @override
  Future<ToolPolicy> policy() async => ToolPolicy(rules: {}, mode: 'auto');

  @override
  Future<List<McpServerInfo>> mcpServers() async => [server];

  @override
  Future<McpServerInfo> setMcpToken(String id, String token) async {
    calls.add((id, token));
    await response.future;
    return server;
  }
}

void main() {
  for (final doneFirst in [true, false]) {
    testWidgets('MCP token rejects whitespace and submits once (${doneFirst ? 'Done' : 'Save'} first)', (
      t,
    ) async {
      final session = _Session();
      addTearDown(session.dispose);
      final api = session.api;
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: McpDetail(session: session, id: api.server.id),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = t.element(find.byType(McpDetail)).l10n;
      await t.tap(find.text(l.mcpEnterToken));
      await t.pumpAndSettle();
      final field = find.byType(EditableText);
      // The page behind the dialog has its own Save.
      final save = find.ancestor(of: find.text(l.commonSave), matching: find.byType(TRButton)).last;
      Future<void> done() => t.testTextInput.receiveAction(TextInputAction.done);

      await t.enterText(field, '   ');
      await t.pump();
      await done();
      await t.pump();
      expect(api.calls, isEmpty);
      await t.tap(save);
      await t.pump();
      expect(api.calls, isEmpty);
      expect(field, findsOneWidget);
      expect(find.text(l.requestRequiredField(l.mcpToken)), findsOneWidget);

      await t.enterText(field, '  test-token  ');
      await t.pump();
      // Both events can arrive before the busy state disables the controls.
      final submit = t.widget<TRButton>(save).onPressed!;
      if (doneFirst) {
        await done();
        expect(api.calls, [('service', 'test-token')]);
        submit();
      } else {
        submit();
        expect(api.calls, [('service', 'test-token')]);
        await done();
      }
      await t.pump();
      expect(api.calls, [('service', 'test-token')]);
      api.response.complete();
      await t.pumpAndSettle();
      expect(field, findsNothing);
      expect(api.calls, [('service', 'test-token')]);
    });
  }
}
