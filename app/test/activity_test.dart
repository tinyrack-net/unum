import 'package:unum_app/src/chat/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('activity is restored on open and a stale stream stops claiming progress', () {
    final opened = CoreEvent.fromJson({
      'type': 'opened',
      'items': [],
      'running': true,
      'activity': {'phase': 'generating', 'tool': 'capsule_create', 'started_at': 100, 'updated_at': 161},
    }) as Opened;
    final activity = opened.activity!;
    final now = activity.updatedAt;
    expect(progressLabel(activity, now), 'Preparing the capsule…');
    expect(elapsed(activity.startedAt, now), '1m 1s');
    expect(progressLabel(activity, now.add(const Duration(seconds: 20))), 'Waiting for a response…');
    expect(elapsed(activity.startedAt, activity.startedAt.subtract(const Duration(seconds: 1))), isEmpty);
    expect(elapsed(null, now), isEmpty);
    final compacting = TurnActivity(TurnPhase.compacting, '1/2', now, now);
    expect(progressLabel(compacting, now.add(const Duration(minutes: 3))), contains('1/2'));
  });

  test('tool calls carry their own start time', () {
    final call = CoreEvent.fromJson({
      'type': 'tool_call',
      'id': 'a',
      'name': 'env_exec',
      'arguments': {},
      'started_at': 200,
    }) as ToolCallEvent;
    expect(call.startedAt, DateTime.fromMillisecondsSinceEpoch(200000));
    final legacy = CoreEvent.fromJson({'type': 'tool_call', 'id': 'a', 'name': 'env_exec', 'arguments': {}});
    expect((legacy as ToolCallEvent).startedAt, isNull);
    final item = TranscriptItem.fromJson({
      'type': 'tool',
      'id': 'a',
      'name': 'env_exec',
      'arguments': {},
      'started_at': 200,
    }) as ToolItem;
    expect(item.startedAt, DateTime.fromMillisecondsSinceEpoch(200000));
  });

  test('file actions distinguish drafts and previews without exposing arguments', () {
    const args = {'name': 'private', 'id': 'private', 'text': 'private'};
    expect(describeAction('file_write', args).label, 'Create file');
    expect(describeAction('file_edit', args).label, 'Edit file copy');
    expect(describeAction('file_preview', args).label, 'Preview file');
  });

  test('labels explain capsule actions without leaking tool arguments', () {
    expect(describeAction('dry_run', {'code': 'private', 'tests': 'private'}).label, 'Test code');
    expect(describeAction('runtime_run', {'code': 'private'}).label, 'Run code');
    expect(describeAction('dry_run', {'capsule': 'private'}).label, 'Test capsule');
    expect(describeAction('runtime_run', {'capsule': 'private'}).label, 'Run capsule');
    expect(describeAction('mcp__github__list_issues', {}).label, 'Check issues on GitHub');
    expect(describeAction('mcp__shop__internal_method', {}).label, 'Use Shop');
    expect(describeAction('unknown_tool', {}).label, 'Tool call');
    expect(describeAction('browser_select', {'value': 'private'}).label, 'Select option');
    expect(describeAction('browser_dialog', {}).label, 'Check for a browser dialog');
    expect(describeAction('browser_dialog', {'action': 'accept'}).label, 'Accept a browser dialog');
    expect(describeAction('browser_dialog', {'action': 'dismiss'}).label, 'Dismiss a browser dialog');
    expect(describeAction('browser_blockers', {}).label, 'Check what is blocking the page');
    expect(describeAction('browser_resolve', {'ref': 7}).label, 'Click a button on a blocking pop-up');
    expect(describeAction('browser_wait', {'clear': true}).label, 'Wait for the page to clear');
    expect(describeAction('browser_wait', {'text': 'private'}).label, 'Wait for page');
    for (final name in ['browser_type', 'env_exec', 'capsule_edit', 'files_read', 'browser_open']) {
      expect(
        describeAction(name, {
          'text': 'private',
          'cmd': 'private',
          'url': 'private',
          'name': 'private',
        }).label,
        isNot(contains('private')),
      );
    }
  });

  test('skill actions summarize the skill name, not the file or contents', () {
    const args = {'name': 'capsule-development', 'file': 'guide.md', 'text': 'private'};
    expect(describeAction('skill_read', args).label, 'Read skill');
    expect(describeAction('skill_tree', args).label, 'Skill structure');
    expect(describeAction('skill_list', {}).label, 'List skills');
    for (final tool in ['skill_read', 'skill_tree', 'skill_write']) {
      expect(stepTarget(args, tool: tool), 'capsule-development');
    }
    expect(stepTarget(args, tool: 'skill_list'), isNull);
    expect(stepTarget({'text': 'private'}, tool: 'skill_write'), isNull);
  });

  test('a step names its literal target in one line', () {
    expect(stepTarget({'cmd': '\n git status --short \n git diff', 'env': 'desktop'}), 'git status --short');
    expect(stepTarget({'path': r'C:\work\docs\guide.md'}), 'guide.md');
    expect(stepTarget({'ref': 3, 'text': 'typed value'}), 'typed value');
    expect(stepTarget({'token': 'literal'}), 'literal');
    expect(stepTarget(const {}), isNull);
    expect(stepTarget(null), isNull);
  });
}
