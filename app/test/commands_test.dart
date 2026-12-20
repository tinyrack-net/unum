import 'package:unum_app/src/chat/commands.dart';
import 'package:unum_app/src/core_client.dart';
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
    expect(suggestions('/co'), [ChatCommand.compact]);
    expect(parseCommand('/resume')!.command, ChatCommand.resume);
    expect(suggestions('/re'), [ChatCommand.resume]);
    expect(suggestions('/context'), isEmpty);
    expect(parseCommand('/context')!.command, isNull);
    expect(suggestions('a /co'), isEmpty);
  });
}
