import 'package:agent_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses core events', () {
    expect(
      CoreEvent.fromJson({'type': 'assistant_message', 'text': 'hi'}),
      isA<AssistantMessage>().having((e) => e.text, 'text', 'hi'),
    );
    expect(
      CoreEvent.fromJson({'type': 'tool_result', 'id': '1', 'ok': true, 'output': 'done'}),
      isA<ToolResultEvent>().having((e) => e.ok, 'ok', true),
    );
    expect(CoreEvent.fromJson({'type': 'turn_done'}), isA<TurnDone>());
  });

  test('builds websocket url with token', () {
    const config = CoreConfig(baseUrl: 'https://agent.example/', token: 't');
    expect(config.ws('/ws').toString(), 'wss://agent.example/ws?token=t');
  });

  test('normalizes server addresses', () {
    expect(CoreConfig.normalize(' 192.168.0.10:7000/ '), 'http://192.168.0.10:7000');
    expect(CoreConfig.normalize('https://agent.example'), 'https://agent.example');
  });

  test('parses server status', () {
    final s = ServerStatus.fromJson({
      'name': 'AGENT',
      'version': '0.1.0',
      'configured': false,
      'llm_defaults': {'base_url': 'https://x/v1', 'model': 'm', 'has_key': true},
    });
    expect(s.configured, isFalse);
    expect(s.llmDefaults.hasKey, isTrue);
  });
}
