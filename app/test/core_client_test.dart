import 'package:agent_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses core events', () {
    expect(
      CoreEvent.fromJson({'type': 'assistant_message', 'text': 'hi'}),
      isA<AssistantMessage>().having((e) => e.text, 'text', 'hi'),
    );
    expect(
      CoreEvent.fromJson({
        'type': 'tool_result',
        'id': '1',
        'ok': true,
        'output': 'done',
      }),
      isA<ToolResultEvent>().having((e) => e.ok, 'ok', true),
    );
    expect(CoreEvent.fromJson({'type': 'turn_done'}), isA<TurnDone>());
  });

  test('builds websocket url with token', () {
    const config = CoreConfig(baseUrl: 'https://agent.example/', token: 't');
    expect(config.ws('/ws').toString(), 'wss://agent.example/ws?token=t');
  });
}
