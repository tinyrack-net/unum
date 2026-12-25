import 'package:unum_app/src/chat/commands.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only exact goal actions become control commands', () {
    expect(suggestions('/go'), [ChatCommand.goal]);
    expect(parseCommand('/goal'), (command: ChatCommand.goal, args: ''));
    expect(parseCommand('//goal pause'), isNull);
    final parsed = parseCommand('/goal pause deployments\nand check tests')!;
    expect(parsed.command!.toJson(parsed.args), {
      'name': 'goal',
      'objective': 'pause deployments\nand check tests',
    });
    for (final action in ['pause', 'resume', 'clear']) {
      expect(ChatCommand.goal.toJson('$action '), {'name': 'goal_$action'});
    }
    expect(ChatCommand.compact.toJson('focus'), {'name': 'compact', 'instructions': 'focus'});
  });

  test('goal snapshot and changes preserve status, reason and explicit clear', () {
    final goal = {
      'objective': 'Check build',
      'status': 'blocked',
      'created_at': 1234,
      'continuations': 3,
      'reason': 'Needs input',
    };
    final opened = CoreEvent.fromJson({
      'type': 'opened',
      'id': 'c',
      'items': [],
      'running': false,
      'goal': goal,
    }) as Opened;
    expect(opened.goal!.objective, 'Check build');
    expect(opened.goal!.createdAt, 1234);
    expect(opened.goal!.continuations, 3);
    expect(opened.goal!.reason, 'Needs input');
    expect(opened.goal!.status, GoalStatus.blocked);
    expect(opened.goal!.toJson(), goal);
    final withId = {...goal, 'id': '030658b0-1283-4878-badd-aa7f436f7a78', 'reason': null};
    final snapshot = Goal.fromJson(withId);
    expect(ChatCommand.goal.toJson(' Another goal ', replaceGoal: snapshot), {
      'name': 'goal',
      'objective': 'Another goal',
      'replace_goal': withId,
    });
    expect(ChatCommand.goal.toJson('resume', replaceGoal: snapshot), {'name': 'goal_resume'});
    for (final status in GoalStatus.values) {
      final event = CoreEvent.fromJson({
        'type': 'goal_changed',
        'goal': {...goal, 'status': status.name, 'reason': null},
      }) as GoalChanged;
      expect(event.goal!.status, status);
      expect(event.goal!.reason, isNull);
    }
    expect((CoreEvent.fromJson({'type': 'goal_changed', 'goal': null}) as GoalChanged).goal, isNull);
  });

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
