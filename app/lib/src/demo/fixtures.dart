import 'dart:convert';

import '../core_client.dart';

// A small deterministic bar chart for the real thumbnail decoder.
final previewBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAKAAAABgCAIAAAAVRe7OAAABPklEQVR4nO3asQ2CUBRAUTEOwQoMYccado5l5yguZmljQUM+3JxTE/KTmxfghWle1gtd19EHYF8CxwkcJ3CcwHECxwkcJ3CcwHECxwkcdxt9AH7u7+eWyz6P1/Z7muA4geMEjhM4TuA4geN8Jv2xx+fKKCY4TuA4geMEjhM4TuA4geMEjjv0oqO0cBjFBMcJHCdw3KGfwWd0tPcGExwncJzAcQLHCRwncJzAcQLHZRcdR1s4jGKC4wSOEzhO4DiB4wSOEzhO4DiB4wSO27SqtPY7LxMcJ3CcwHECxwkcJ3CcwHECxwkct/tPd7ZgY5ngOIHjBI4TOE7gOIHjBI4TOE7gOIHjBI4TOE7gOIHjBI4TOE7gOIHjBI4TOE7gOIHjpnlZR5+BHZngOIHjBI4TOE7gOIHjBI4TOE7gOIHjvg1nFtfuzSTFAAAAAElFTkSuQmCC',
);
final attachments = [
  for (final id in ['cover', 'chart'])
    ChatAttachment(id, '$id.png', 'image/png', previewBytes.length, 160, 96),
  const ChatAttachment('report', 'review-2026-12-19.md', 'text/markdown', 3200, null, null),
];

List<TranscriptItem> agentBatch() => [
  for (final (i, state) in ['completed', 'failed', 'running'].indexed)
    SubagentItem(
      SubagentRun.fromJson({
        'id': 'agent-$i',
        'batch': 'release',
        'model': 'demo',
        'status': state,
        'steps': i + 1,
        'started_at': i < 2 ? 1750000000 : DateTime.now().millisecondsSinceEpoch ~/ 1000 - 24,
        if (i < 2) 'finished_at': 1750000010,
        'usage': {'input': 1500, 'output': 320},
        'activity': [
          {
            'tool': 'read',
            'arguments': {'path': 'README.md'},
            'ok': true,
            'output': '# Release checklist',
          },
        ],
        'task': {
          'agent': 'reviewer',
          'title': ['Docs', 'Web', 'Mobile'][i],
          'task': 'Review the release checklist.',
        },
        if (i < 2) 'result': i == 0 ? 'README.md ✓' : 'Build failed · exit 1',
      }),
    ),
];

const toolBatch = [
  ToolItem('read', 'read', {'path': 'README.md'}, ok: true, output: '# Release checklist'),
  ToolItem('test', 'shell', {'command': 'flutter test'}, ok: false, output: '1 test failed'),
  ToolItem('logs', 'read', {'path': 'out/test.log'}, ok: true, output: 'Expected: 3\nActual: 2'),
];

/// Prose, tools and subagents interleaved, as in a long delegated reply.
List<TranscriptItem> workBatch({required bool running}) {
  ToolItem call(String id, String name, Map<String, Object?> args, {bool ok = true}) =>
      ToolItem(id, name, args, ok: ok, output: ok ? 'ok' : 'exit 1');
  return [
    const AssistantItem('I’ll check the release notes and the current build first.'),
    call('w1', 'read', {'path': 'README.md'}),
    call('w2', 'shell', {'command': 'flutter test'}, ok: false),
    call('w3', 'read', {'path': 'out/test.log'}),
    for (final item in agentBatch())
      if (item is SubagentItem && !item.run.active) item,
    call('w4', 'read', {'path': 'docs/mobile.md'}),
    call('w5', 'shell', {'command': 'flutter analyze'}),
    const AssistantItem('The failing test is outdated. I’ll check the fix on each platform.'),
    call('w6', 'shell', {'command': 'flutter test'}),
    if (running) const ToolItem('w7', 'shell', {'command': 'flutter build web'}),
  ];
}

class Fixtures {
  Fixtures(this.count, this.longNames);
  final int count;
  final bool longNames;
  String name(String text, int i) => '${longNames ? '$text ' * 12 : text} ${i + 1}';
  List<Map<String, dynamic>> rows(Map<String, dynamic> Function(int) build) => [
    for (var i = 0; i < count; i++) {'id': 'item-$i', 'updated_at': 1750000000, ...build(i)},
  ];
  late final notes = rows(
    (i) => {'title': name('Release notes', i), 'content': '## Review\n\n- Web\n- Mobile', 'revision': 1},
  );
  late final skills = rows(
    (i) => {
      'name': 'review-$i',
      'description': name('Review release artifacts', i),
      'enabled': i.isEven,
      'source': i == 0 ? 'system' : 'user',
      'files': [],
      'body': 'Check the release checklist.',
    },
  );
  late final servers = rows(
    (i) => {
      'name': 'studio-$i',
      'title': name('Studio', i),
      'url': 'https://studio-$i.invalid/mcp',
      'source': 'user',
      'enabled': i % 4 != 3,
      'auth': i % 4 == 1 ? 'oauth' : 'none',
      'status': ['connected', 'needs_auth', 'error', 'disabled'][i % 4],
      'connection': ['connected', 'needs_auth', 'error', 'connected'][i % 4],
      if (i % 4 == 2) 'last_error': 'HTTP 503',
      'tools': i % 4 == 0
          ? [
              {'name': 'list_documents', 'description': 'List documents', 'read_only': true},
              {'name': 'create_document', 'description': 'Create a document'},
            ]
          : [],
    },
  );
  late final secrets = rows(
    (i) => {
      'kind': ['login', 'api_token', 'o_auth'][i % 3],
      'name': name('Studio', i),
      'origins': ['https://studio-$i.invalid', if (i % 3 == 1) 'https://api-$i.invalid'],
      'fields': i % 3 == 0 ? ['username', 'password'] : ['token'],
      if (i.isOdd) 'last_used_at': 1750000100,
    },
  );
  late final tasks = rows(
    (i) => {
      'revision': 1,
      'state': i.isEven ? 'active' : 'paused',
      'last_state': i.isEven ? 'succeeded' : 'failed',
      'next_at': 1900000000,
      'unread': i == 0 ? 1 : 0,
      'definition': {
        'name': name('Daily review', i),
        'trigger': {'frequency': 'daily', 'time': '09:00', 'timezone': 'Asia/Seoul', 'date': '2026-01-01'},
        'action': {'type': 'agent', 'prompt': 'Review the daily report.'},
      },
    },
  );
  // One full page and a short final page, newest first.
  List<ScheduleJson> scheduleHistory(ScheduledTask task, int offset, int limit) {
    final runs = <ScheduleJson>[];
    for (var i = offset; i < 32 && runs.length < limit; i++) {
      final at = task.next - (i + 1) * Duration.secondsPerDay;
      final failed = i == 0 ? task.last == 'failed' : i % 5 == 1;
      runs.add({
        'id': '${task.id}-run-$i',
        'sequence': 32 - i,
        'scheduled_at': at,
        'started_at': at + 1,
        'finished_at': at + 13,
        'manual': i % 7 == 2,
        'state': failed ? 'failed' : 'succeeded',
        'result': failed ? 'Report unavailable.' : 'Daily report reviewed.',
        if (!failed) 'conversation': 'demo',
      });
    }
    return runs;
  }

  late final sessions = rows(
    (i) => {
      'name': name(i.isEven ? 'Studio' : 'Phone', i),
      'current': i == 0,
      'created_at': 1750000000,
      'last_seen': 1750000000,
    },
  );
  int retention = 30;
  late final files = [
    for (var i = 0; i < count; i++)
      <String, dynamic>{
        'file': {
          'id': 'preview-$i',
          'name': '${name('Report', i)}.png',
          'mime': 'image/png',
          'size': previewBytes.length,
          'width': 160,
          'height': 96,
        },
        'conversation': 'demo',
        'title': 'Release review',
        'received': i.isEven,
        'kept': i % 3 == 0,
        'sent_at': 1750000000 - i * 3600,
      },
  ];
  Map<String, dynamic> get timeline => {
    'days': retention,
    'count': files.length,
    'bytes': files.length * previewBytes.length,
    'transfers': files,
  };
  late final capsules = [for (var i = 0; i < count; i++) name('Dashboard', i)];
}
