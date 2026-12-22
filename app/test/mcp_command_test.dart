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
  final calls = <(String, bool)>[];
  final pending = {'alpha': Completer<void>(), 'beta': Completer<void>()};
  final enabled = {'alpha': true, 'beta': true};
  int reads = 0;

  McpServerInfo server(String id) => McpServerInfo.fromJson({
    'id': id,
    'name': id,
    'title': id,
    'url': 'https://$id.test/mcp',
    'auth': 'none',
    'enabled': enabled[id]!,
    'source': 'user',
    'status': enabled[id]! ? 'connected' : 'disabled',
    'tools': [],
  });

  @override
  Future<List<EnvInfo>> envs() async => [];

  @override
  Future<String> mcpAccess() async => 'use';

  @override
  Future<List<McpServerInfo>> mcpServers() async {
    reads++;
    return enabled.keys.map(server).toList();
  }

  @override
  Future<McpServerInfo> setMcpEnabled(String id, bool value) async {
    calls.add((id, value));
    await pending[id]!.future;
    enabled[id] = value;
    return server(id);
  }
}

void main() {
  testWidgets('MCP toggles lock per server and a successful reload preserves another server’s error', (
    t,
  ) async {
    final session = _Session();
    addTearDown(session.dispose);
    final api = session.api;
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: McpSettings(session: session)),
      ),
    );
    await t.pumpAndSettle();
    Finder toggle(String id) =>
        find.descendant(of: find.byKey(ValueKey(id)), matching: find.byType(TRSwitch));
    TRSwitch control(String id) => t.widget<TRSwitch>(toggle(id));

    // Two events can reach the same callback before the next frame.
    final change = control('alpha').onCheckedChange!;
    change(false);
    change(false);
    await t.pump();
    expect(api.calls, [('alpha', false)]);
    await t.tap(toggle('beta'));
    await t.pump();
    expect(api.calls, [('alpha', false), ('beta', false)]);

    const failure = 'alpha toggle failed';
    api.pending['alpha']!.completeError(const ApiException(503, failure));
    await t.pump();
    await t.pump();
    expect(find.textContaining(failure), findsOneWidget);
    final reads = api.reads;
    api.pending['beta']!.complete();
    await t.pumpAndSettle();
    expect(api.reads, greaterThan(reads));
    expect(control('alpha').checked, isTrue);
    expect(control('beta').checked, isFalse);
    expect(find.textContaining(failure), findsOneWidget);
  });
}
