import 'package:unum_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a conversation keeps the model of its last message', () {
    final items = <TranscriptItem>[
      TranscriptItem.fromJson({'type': 'user', 'text': 'legacy'}),
    ];
    expect(ModelSelection.restore(items), isNull);
    items.add(
      TranscriptItem.fromJson({
        'type': 'user',
        'text': 'first',
        // Older servers also sent whether the route followed the default.
        'route': {'provider': 'p', 'model': 'm', 'pinned': false},
      }),
    );
    items.add(const AssistantItem('response'));
    expect(ModelSelection.restore(items)?.toJson(), {'mode': 'pinned', 'provider': 'p', 'model': 'm'});
    items.add(const UserItem('switch', route: TurnModel('q', 'n', contextWindow: 4096)));
    expect(ModelSelection.restore(items)?.toJson(), {
      'mode': 'pinned',
      'provider': 'q',
      'model': 'n',
      'context_window': 4096,
    });
  });
  test('parses core events', () {
    expect(
      CoreEvent.fromJson({'type': 'assistant_delta', 'text': 'hi'}),
      isA<AssistantDelta>().having((e) => e.text, 'text', 'hi'),
    );
    expect(CoreEvent.fromJson({'type': 'assistant_start'}), isA<AssistantStart>());
    expect(
      CoreEvent.fromJson({'type': 'tool_result', 'id': '1', 'ok': true, 'output': 'done'}),
      isA<ToolResultEvent>().having((e) => e.ok, 'ok', true),
    );
    expect(
      CoreEvent.fromJson({'type': 'turn_done'}),
      isA<TurnDone>().having((e) => e.stopped, 'stopped', false),
    );
    expect(
      CoreEvent.fromJson({'type': 'turn_done', 'stopped': true}),
      isA<TurnDone>().having((e) => e.stopped, 'stopped', true),
    );
  });

  test('parses an opened conversation with its transcript', () {
    final e = CoreEvent.fromJson({
      'type': 'opened',
      'id': 'c1',
      'running': true,
      'items': [
        {'type': 'user', 'text': 'hi'},
        {'type': 'assistant', 'text': 'hello'},
        {'type': 'tool', 'id': 't', 'name': 'env_list', 'arguments': {}, 'ok': null, 'output': null},
        {'type': 'error', 'message': 'boom'},
      ],
    });
    expect(e, isA<Opened>().having((o) => o.running, 'running', true));
    final items = (e as Opened).items;
    expect(items.map((i) => i.runtimeType), [UserItem, AssistantItem, ToolItem, ErrorItem]);
    expect((items[2] as ToolItem).ok, isNull);
  });

  test('parses a created conversation', () {
    final e = CoreEvent.fromJson({
      'type': 'created',
      'conversation': {'id': 'c1', 'title': 'Hi', 'created_at': 1, 'updated_at': 2},
    });
    expect(e, isA<Created>().having((c) => c.conversation.title, 'title', 'Hi'));
  });

  test('builds websocket url with token', () {
    const config = CoreConfig(baseUrl: 'https://unum.example/', token: 't');
    expect(config.ws('/ws').toString(), 'wss://unum.example/ws?token=t');
  });

  test('normalizes server addresses', () {
    expect(CoreConfig.normalize(' 192.168.0.10:7000/ '), 'http://192.168.0.10:7000');
    expect(CoreConfig.normalize('https://unum.example'), 'https://unum.example');
  });

  test('parses server status', () {
    final s = ServerStatus.fromJson({
      'name': 'Unum',
      'version': '0.1.0',
      'configured': false,
      'auth': {'mode': 'password'},
      'llm_defaults': {'presets': [], 'base_url': 'https://x/v1', 'model': 'm', 'has_key': true},
    });
    expect(s.configured, isFalse);
    expect(s.llmDefaults.hasKey, isTrue);
  });
}
