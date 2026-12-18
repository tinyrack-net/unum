import 'package:agent_app/src/chat/commands.dart';
import 'package:agent_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('commands preserve focus, leave absolute paths and escapes alone', () {
    expect(parseCommand('/compact keep API\nand tests'), (
      command: ChatCommand.compact,
      args: 'keep API\nand tests',
    ));
    expect(parseCommand('/unknown')!.command, isNull);
    expect(parseCommand('/home/dev/project'), isNull);
    expect(parseCommand('//compact'), isNull);
    expect(suggestions('/co'), [ChatCommand.compact, ChatCommand.context]);
    expect(suggestions('a /co'), isEmpty);
  });
}
