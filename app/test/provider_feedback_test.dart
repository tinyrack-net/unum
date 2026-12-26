import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_setup.dart';
import 'package:unum_app/src/chat/model_picker.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/setup_page.dart';
import 'package:unum_app/main.dart';

import 'support/connections.dart';
import 'support/providers.dart';

const _check = 'POST /api/llm/connections/check';
const _setup = 'POST /api/setup';
const _access = {'setup_code': 'CODE', 'setup_ticket': 'ticket'};

Future<(ConnectionServer, List<String>)> _open(
  WidgetTester t, {
  bool key = true,
  String url = 'https://server.test/v1',
}) async {
  final server = ConnectionServer();
  final tokens = <String>[];
  await show(
    t,
    SetupPage(
      config: CoreConfig(baseUrl: 'https://unum.example', backend: _Backend(server)),
      status: ServerStatus.fromJson({
        'name': 'Unum',
        'version': 'test',
        'configured': false,
        'auth': {'mode': 'oidc'},
        'llm_defaults': {
          'base_url': url,
          'model': 'server-model',
          'has_key': key,
          'presets': DemoBackend.presets,
        },
      }),
      setupTicket: 'ticket',
      onDone: tokens.add,
    ),
  );
  await t.enterText(input(find.byKey(const ValueKey('setup-code'))), 'CODE');
  await press(t, 'Continue');
  return (server, tokens);
}

class _Backend implements LocalBackend {
  _Backend(this.server);
  final ConnectionServer server;
  @override
  get client => server.client;
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => throw UnimplementedError();
}

void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  testWidgets('the server default connects with its own model preselected', (t) async {
    final (server, tokens) = await _open(t);
    await press(t, l.setupDefaults);
    expect(server.sent(_check), [
      {
        'setup': _access,
        'connection': {'kind': 'server'},
      },
    ]);
    expect(t.widget<TRSelect<String>>(modelSelect).value, 'server-model');
    await press(t, l.setupFinish);
    expect(server.sent(_setup).single['connection'], {
      'draft_id': 'draft-1',
      'default_model': 'server-model',
    });
    expect(server.sent(_setup).single, isNot(contains('provider')));
    expect(tokens, ['token']);
  });

  testWidgets('accounts sign in during setup, authorized by the setup code', (t) async {
    captureLinks(t);
    final (server, tokens) = await _open(t);
    await choose(t, 'claude');
    expect(find.textContaining('nofficial'), findsNothing);
    await press(t, l.providerOpenSignIn);
    expect(server.sent('POST /api/llm/connections/account/claude/start'), [
      {'setup': _access},
    ]);
    await type(t, callbackField, 'code#state');
    await press(t, 'Connect');
    expect(server.sent(_check).single, {
      'setup': _access,
      'connection': {'kind': 'account', 'vendor': 'claude', 'callback': 'code#state'},
    });
    t.widget<TRSelect<String>>(modelSelect).onValueChange!('alpha');
    await t.pumpAndSettle();
    await press(t, l.setupFinish);
    expect(tokens, ['token']);
  });

  testWidgets('later skips the connection, and Back returns to the picker first', (t) async {
    final (server, tokens) = await _open(t, key: false, url: 'https://api.openai.com/v1');
    // Without a key the built-in endpoint is not a server configuration.
    expect(find.text(l.setupDefaults), findsNothing);
    await choose(t, 'groq');
    await type(t, keyField, 'key');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await press(t, 'Discard');
    expect(find.byKey(const ValueKey('provider-search')), findsOneWidget);
    await press(t, l.setupLater);
    expect(server.sent(_check), isEmpty);
    expect(server.sent(_setup).single, isNot(contains('connection')));
    expect(tokens, ['token']);
  });

  testWidgets('a rejected key and an unreachable server read the same as in Settings', (t) async {
    final (server, _) = await _open(t);
    server.checks.addAll([
      ConnectionServer.failure(400, 'key_rejected'),
      ConnectionServer.failure(502, 'unreachable'),
    ]);
    await choose(t, 'groq');
    await type(t, keyField, 'key');
    await press(t, 'Connect');
    expect(errorOf(t, keyField), l.providerKeyRejected);
    await press(t, 'Connect');
    expect(find.text(l.providerUnreachable), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('without a default a new chat asks for one', (t) async {
    final session = Scenario.find('chat.no-default')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(UnumApp(session: session));
    await t.pumpAndSettle();
    expect(find.text(l.chatDefaultHint), findsOneWidget);
    expect(find.byType(TRChatComposer), findsNothing);
    // A model chosen for this chat is enough to start.
    t.widget<ChatSetup>(find.byType(ChatSetup)).onChanged(const ModelSelection('demo', 'demo'));
    await t.pumpAndSettle();
    expect(find.text(l.chatDefaultHint), findsNothing);
    expect(find.byType(TRChatComposer), findsOneWidget);
  });

  testWidgets('the chat model field takes an unlisted model of any provider', (t) async {
    final session = ConnectionSession(
      ConnectionServer(
        providers: [
          providerJson('a', name: 'A'),
          providerJson('b', name: 'B'),
        ],
      ),
    );
    addTearDown(session.queries.dispose);
    final chosen = <ModelChoice>[];
    await show(t, ModelSelect(session: session, value: null, onChanged: chosen.add));
    final select = t.widget<TRSelect<ModelChoice>>(find.byType(TRSelect<ModelChoice>));
    expect(select.value, isNull);
    expect(select.items.last.label, l.modelManual);
    expect(select.filter!(select.items.last, 'zzz'), isTrue);
    await t.tap(find.byType(TRSelect<ModelChoice>));
    await t.pumpAndSettle();
    await press(t, l.modelManual);
    await press(t, l.modelProvider);
    await press(t, 'B');
    await type(t, modelId, 'private');
    await press(t, 'Apply');
    expect(chosen, [(provider: 'b', model: 'private')]);
  });
}
