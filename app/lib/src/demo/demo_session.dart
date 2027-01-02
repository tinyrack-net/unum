import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:uuid/uuid.dart';

import '../core_client.dart';
import '../session.dart';
import 'agent_preview.dart';
import 'architecture.dart';
import 'capsule_refresh.dart';
import 'fixtures.dart';
import 'options.dart';
import 'policy_tools.dart';
import 'prompts.dart';
import 'requests.dart';

const demoOrigin = 'https://demo.invalid';

/// Replacing this session resets the whole fixture, including query caches.
class DemoSession extends AppSession {
  DemoSession(String scenario, String route, AppStage start, [Set<DemoFlag> flags = const {}])
    : backend = DemoBackend(scenario, flags),
      super.demo() {
    initialRoute = route;
    config = CoreConfig(
      baseUrl: demoOrigin,
      token: start == AppStage.ready || start == AppStage.unreachable ? 'demo' : null,
      backend: backend,
    );
    status = ServerStatus.fromJson({...backend.status, 'configured': start != AppStage.setup});
    developer = true;
    stage = start;
    if (start == AppStage.unreachable) error = 'HTTP 503';
    projects = backend.projects.map(Project.fromJson).toList();
    if (scenario == 'chat.activity') {
      activity.seed([
        ConversationActivity(id: 'build', state: 'running'),
        ConversationActivity(id: 'review', state: 'waiting'),
        ConversationActivity(id: 'audit', state: 'running'),
        ConversationActivity(id: 'translations', state: 'waiting'),
        ConversationActivity(id: 'report', outcome: 'completed', resultSeq: 1),
        ConversationActivity(id: 'tests', outcome: 'failed', resultSeq: 1),
      ]);
    }
    conversations = backend.summaries.map(ConversationSummary.fromJson).toList();
  }
  final DemoBackend backend;
  Alignment launcher = Alignment.centerRight;
  bool _opened = false;

  void _move(AppStage next) {
    error = null;
    config = config!.withToken(next == AppStage.ready ? 'demo' : null);
    stage = next;
    notifyListeners();
  }

  @override
  Future<void> boot() async {}
  @override
  // Synthetic errors are scoped to the next demo action, not a live outage.
  void checkConnection() {}
  @override
  Future<void> open(CoreConfig c, {ServerStatus? verified}) async =>
      _move(c.token == null ? AppStage.login : AppStage.ready);
  @override
  Future<void> connect(String url, bool Function() current) async {
    if (current()) _move(AppStage.login);
  }

  @override
  Future<void> signedIn(String token) async => _move(AppStage.ready);
  @override
  Future<void> signOut() async => _move(AppStage.login);
  @override
  Future<void> unauthorized() => signOut();
  @override
  Future<void> changeServer() async => _move(AppStage.connect);
  @override
  Future<void> setDeveloper(bool enabled) async {
    if (!enabled) toggleDemo?.call();
  }

  @override
  void dispose() {
    backend.gate.dispose();
    backend.client.close();
    device.link.dispose();
    super.dispose();
  }
}

/// Run the same action as a tap, once the production page has its data.
extension DemoActions on AppSession {
  void onScenario(BuildContext context, String id, VoidCallback action) {
    final session = this;
    if (session is! DemoSession || session._opened || session.backend.scenario != id) return;
    session._opened = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) action();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}

typedef _Json = Map<String, dynamic>;

class DemoBackend implements LocalBackend {
  DemoBackend(this.scenario, this.flags);
  final String scenario;
  final Set<DemoFlag> flags;
  final captureFiles = <String, List<int>>{};
  final gate = RequestGate();
  final resultSequences = <String, int>{'report': 1, 'tests': 1};
  final _browserProfiles = <_Json>[
    {
      'id': 'personal',
      'name': '개인',
      'description': '개인 메일, 쇼핑, 커뮤니티처럼 내 계정으로 쓰는 사이트',
      'logins': [
        {
          'id': 'mail',
          'name': '개인 메일',
          'origins': ['https://mail.example.com'],
        },
      ],
    },
    {
      'id': 'work',
      'name': '업무',
      'description': '회사 계정으로 로그인하는 사이트. 팀 워크스페이스와 사내 문서를 볼 때 사용',
      'logins': [
        {
          'id': 'team',
          'name': '팀 워크스페이스',
          'origins': ['https://team.example.com'],
        },
        {
          'id': 'docs',
          'name': '사내 문서',
          'origins': ['https://docs.example.com'],
        },
      ],
    },
    {'id': 'research', 'name': '연구', 'description': '', 'logins': <_Json>[]},
  ];
  bool get _setup => scenario.startsWith('chat.setup');
  Map<String, String> get parameters => {
    'demo': scenario,
    if (flags.isNotEmpty) 'flags': flags.map((f) => f.name).join(','),
  };
  int size(int normal) => scenario.endsWith('.empty')
      ? 0
      : flags.contains(DemoFlag.single)
      ? 1
      : flags.contains(DemoFlag.many) || scenario == 'env.many'
      ? 100
      : normal;
  late final fixtures = Fixtures(size(4), flags.contains(DemoFlag.longNames));
  @override
  late final http.Client client = MockClient(_handle);
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => _DemoChat(config, onReceive, this);

  static final presets = [
    for (final (id, name, kind, url) in const [
      ('codex', 'OpenAI Codex', 'account', 'https://chatgpt.com/backend-api/codex'),
      ('claude', 'Claude', 'account', 'https://api.anthropic.com/v1'),
      ('openai', 'OpenAI', 'api_key', 'https://api.openai.com/v1'),
      ('anthropic', 'Anthropic', 'api_key', 'https://api.anthropic.com/v1'),
      ('gemini', 'Google Gemini', 'api_key', 'https://generativelanguage.googleapis.com/v1beta'),
      ('opencode-go', 'OpenCode Go', 'api_key', 'https://opencode.ai/inference/go/openai/v1'),
      ('openrouter', 'OpenRouter', 'api_key', 'https://openrouter.ai/api/v1'),
      ('deepseek', 'DeepSeek', 'api_key', 'https://api.deepseek.com/v1'),
      ('groq', 'Groq', 'api_key', 'https://api.groq.com/openai/v1'),
      ('mistral', 'Mistral', 'api_key', 'https://api.mistral.ai/v1'),
      ('xai', 'xAI', 'api_key', 'https://api.x.ai/v1'),
      ('ollama', 'Ollama', 'local', 'http://localhost:11434/v1'),
      ('lmstudio', 'LM Studio', 'local', 'http://localhost:1234/v1'),
      ('bifrost', 'Bifrost', 'local', ''),
      ('custom', 'Custom', 'custom', ''),
    ])
      <String, dynamic>{
        'id': id,
        'name': name,
        'kind': kind,
        'base_url': url,
        'protocol': id == 'openai' ? 'responses' : 'chat',
        'auth': 'bearer',
        'auth_header': '',
        'header_templates': <String, String>{},
      },
  ];
  static Map<String, dynamic> provider(
    String id,
    String name,
    Map<String, dynamic> preset, {
    String key = 'vault',
  }) => {
    ...preset,
    'id': id,
    'name': name,
    if (preset['kind'] != 'custom') 'preset': preset['id'],
    if (preset['id'] == 'codex') 'codex_default_version': '0.180.0',
    'extra_body': <String, dynamic>{},
    'model_overrides': <String, dynamic>{},
    'model_efforts': <String, dynamic>{},
    'automatic_windows': <String, dynamic>{},
    'key_source': key,
    'header_names': <String>[],
  };
  static _Json _preset(String id) => presets.firstWhere((p) => p['id'] == id);
  static const _models = ['deepseek-v4.1-flash', 'example-model-a', 'example-model-b'];
  final _drafts = <String, _Json>{};

  /// A stateful stand-in for the connection API. Any key works except in the
  /// scenarios that show a failure.
  http.Response _connections(
    String method,
    List<String> path,
    _Json input,
    http.Response Function(Object data, [int status]) reply,
  ) {
    final data = resources['/api/settings/providers'] as _Json;
    final list = data['providers'] as List<_Json>;
    if (path.contains('account')) {
      return reply({
        'url': path.contains('claude') ? 'https://claude.ai/oauth' : 'https://auth.openai.com/oauth',
      });
    }
    if (path.last == 'check') {
      if (scenario == 'model.create.rejected') {
        return reply({'error': 'key rejected', 'code': 'key_rejected'}, 400);
      }
      if (scenario == 'model.create.unreachable') {
        return reply({'error': 'unreachable', 'code': 'unreachable'}, 502);
      }
      final connection = input['connection'] as _Json;
      final preset = _preset('${connection['preset'] ?? connection['vendor'] ?? 'custom'}');
      final id = 'draft-${++nextId}';
      _drafts[id] = {
        ...provider('', preset['name'] as String, preset),
        for (final field in ['base_url', 'protocol', 'auth', 'auth_header', 'header_templates', 'extra_body'])
          field: ?connection[field],
      };
      if (scenario == 'model.account.retry') {
        return reply({'draft_id': id, 'models': <String>[], 'listing': 'unreachable'});
      }
      final listed = scenario != 'model.create.manual';
      return reply({
        'draft_id': id,
        'models': listed ? _models : <String>[],
        'listing': listed ? 'ok' : 'unsupported',
      });
    }
    if (method == 'POST' && path.length == 3) {
      final draft = _drafts.remove(input['draft_id']);
      if (draft == null) return reply({'error': 'expired', 'code': 'draft_expired'}, 410);
      final base = '${input['name'] ?? draft['name']}';
      var name = base;
      for (var i = 2; list.any((p) => p['name'] == name); i++) {
        name = '$base $i';
      }
      final id = 'connection-${++nextId}';
      list.add({...draft, 'id': id, 'name': name});
      resources['/api/settings/providers/$id/models'] = _models;
      if (input['default_model'] != null) {
        data['default_model'] = {'provider': id, 'model': input['default_model']};
      }
      return reply(data);
    }
    if (method == 'PUT' && path.last == 'default') {
      data['default_model'] = input;
      return reply(data);
    }
    final row = list.where((p) => p['id'] == path[3]).firstOrNull;
    if (row == null) return reply({'error': 'unknown provider', 'code': 'invalid'}, 404);
    if (path.last == 'options') {
      return reply({
        'efforts': ['low', 'medium', 'high'],
        'default_effort': null,
      });
    }
    if (method == 'DELETE') {
      if ((data['default_model'] as Map?)?['provider'] == row['id']) {
        if (list.length > 1) return reply({'error': 'default provider', 'code': 'invalid'}, 409);
        data.remove('default_model');
      }
      list.remove(row);
    } else {
      final draft = _drafts.remove(input['draft_id']);
      if (draft != null) row.addAll({...draft, 'id': row['id'], 'name': row['name']});
      if (draft?['kind'] == 'custom') row.remove('preset');
      if (input['codex_version'] case final String version) {
        row['codex_version'] = version.isEmpty ? null : version;
      }
      row.addAll({
        for (final field in [
          'name',
          'model_overrides',
          'model_input_overrides',
          'model_output_overrides',
          'model_efforts',
        ])
          field: ?input[field],
      });
    }
    return reply(data);
  }

  /// Settings scenes show one connection of every kind.
  bool get _allKinds => scenario.startsWith('settings.model') || scenario.startsWith('model.');
  bool get _noConnections => const {
    'settings.model.empty',
    'model.create.default',
    'model.create.manual',
    'model.account.retry',
  }.contains(scenario);
  bool get _noDefault =>
      _noConnections || scenario == 'settings.model.no-default' || scenario == 'chat.no-default';

  late final status = <String, dynamic>{
    'protocol_version': appProtocolVersion,
    'name': 'Unum Demo',
    'version': '1.0.0',
    'configured': true,
    'auth': {'mode': 'password'},
    'llm_defaults': {'model': 'demo', 'has_key': true, 'base_url': demoOrigin, 'presets': presets},
  };
  Map<String, dynamic> summary(String id, String title) => {
    'id': id,
    'title': title,
    'created_at': 1750000000,
    'updated_at': 1750000000,
  };
  late final _folders = {
    '/',
    '/home',
    '/home/alex',
    '/home/alex/docs',
    '/home/alex/unum',
    '/home/alex/unum/app',
  };
  late final projects = <_Json>[
    if (scenario == 'chat.activity')
      {'id': 'workspace', 'name': 'Workspace', 'env': 'studio-1', 'path': '/home/alex'},
  ];
  late final summaries = [
    if (scenario == 'chat.main') summary('main', 'Unum')..['is_main'] = true,
    summary('demo', switch (scenario) {
      'chat.html' => 'Unum architecture',
      'chat.capsule' => 'Counter',
      'chat.request.ledger' => '가계부 · 월별 지출 분석',
      'chat.long' => 'Release review: desktop and mobile updates, accessibility checks, deployment schedule and final approval for the next production rollout',
      'chat.request.subscriptions' || 'chat.request.schedule' => '주간 구독 보고서',
      'chat.request.message' => '업무 보고',
      _ => 'Release review',
    }),
    if (scenario == 'chat.activity') ...[
      summary('build', 'Build artifacts')..['project'] = 'workspace',
      summary('review', 'Review changes')..['project'] = 'workspace',
      summary('audit', 'Dependency audit'),
      summary('translations', 'Translation review'),
      summary('report', 'Weekly report'),
      summary('tests', 'Integration tests'),
    ],
  ];
  int archiveDays = 0;
  late final archives = <_Json>[
    for (final (i, title) in ['Release notes', 'Project roadmap', 'Design review'].indexed.take(size(3)))
      {
        'conversation': summary('archive-$i', title),
        'archived_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 - (i + 1) * 86400,
      },
  ];
  int nextId = 0;
  late final history = <String, List<TranscriptItem>>{
    if (scenario == 'chat.activity') ...{
      'report': [const UserItem('Summarize this week.'), const AssistantItem('All milestones reached.')],
      'tests': [const UserItem('Run the tests.'), const ErrorItem('Runtime unavailable')],
      for (final id in ['build', 'review', 'audit', 'translations']) id: [UserItem('Review $id.')],
    },
    if (scenario == 'chat.html')
      'demo': [
        const UserItem('Show how Unum runs a shell command.'),
        AssistantAttachmentItem(architectureAttachment),
      ]
    else
      'demo': scenario == 'chat.capsule'
          ? const [
              UserItem('Make a counter with a step size I can change.'),
              ToolItem('test', 'capsule_preview', {}, ok: true, output: '{"views":["<p>Count: 3</p>"]}'),
              ToolItem(
                'save',
                'capsule_save',
                {'capsule': 'counter-0', 'title': 'Counter 1', 'revision': 0},
                ok: true,
                output: '{"id":"counter-0","title":"Counter 1","revision":1}',
              ),
              RequestItem(
                'grant',
                ApprovalRequest(
                  tool: 'capsule_save',
                  arguments: {'capsule': 'counter-0', 'title': 'Counter 1', 'revision': 0},
                  summary: 'Create capsule',
                ),
                RequestApproved(),
              ),
              AssistantItem('Your counter is ready. Change **Step**, then choose **Add** or **Subtract**.'),
            ]
          : [
              if (scenario == 'chat.streaming') ...[
                const UserItem('Did the build pass?'),
                const AssistantItem('The desktop and mobile builds passed.'),
              ],
              if (scenario == 'chat.long' || flags.contains(DemoFlag.longChat))
                for (var i = 1; i <= 50; i++) ...[
                  UserItem('Review #$i'),
                  AssistantItem('**#$i** · ${'Report ' * 30}'),
                ],
              UserItem(
                switch (scenario) {
                  'chat.request.ledger' => '가계부에 월별 지출을 비교하는 차트를 추가해 줘. 카테고리별로 골라서 볼 수 있으면 좋겠어.',
                  'chat.request.subscriptions' => '매주 구독 이메일을 정리해 줘. 어떤 메일을 포함할지 먼저 물어봐 줘.',
                  'chat.request.schedule' => '매주 월요일 아침 9시에 구독 보고서를 만들어 줘.',
                  'chat.request.message' => '민수에게 주간 업무 보고를 보내 줘.',
                  _ => 'Review the release checklist.',
                },
                route: scenario == 'chat.setup.custom'
                    ? const TurnModel(
                        'demo',
                        'gpt-6.2-sol',
                        agentId: 'c06840cd-3515-4100-947d-633b039c7ba0',
                        effort: 'xhigh',
                      )
                    : null,
                attachments: scenario == 'chat.attachments' || flags.contains(DemoFlag.files)
                    ? attachments
                    : const [],
              ),
              if (const {'chat.history', 'chat.tools', 'chat.running'}.contains(scenario) ||
                  flags.contains(DemoFlag.tools))
                ...toolBatch,
              if (scenario == 'chat.agents') ...agentBatch(),
              if (scenario.startsWith('chat.work')) ...workBatch(running: scenario == 'chat.work.running'),
              if (scenario == 'chat.thinking') ...const [
                SummaryItem(
                  'thinking',
                  '**Checking the release**\n\nThe build is complete, so the remaining risk is the translations. '
                      'I should compare each platform before I answer.\n\n- Web is ready\n- Mobile still needs a review',
                ),
                ThoughtItem(12),
              ],
              if (scenario == 'chat.attachments')
                const AssistantAttachmentItem(
                  ChatAttachment('summary', 'summary.md', 'text/markdown', 128, null, null),
                ),
              if (scenario == 'chat.browser')
                const ToolItem('browse', 'browser_open', {'url': 'https://demo.example'})
              else if (scenario == 'chat.history')
                const AssistantItem('One test failed. I’ll check the log before the release.')
              else if (scenario == 'chat.approval')
                const RequestItem(
                  'review',
                  ApprovalRequest(
                    tool: 'env_read_file',
                    arguments: {'path': 'README.md'},
                    summary: 'Read README.md',
                    rememberChat: true,
                  ),
                  RequestPending(),
                )
              else if (demoRequests[scenario.replaceFirst('chat.request.', '')] case final request?
                  when scenario.startsWith('chat.request.'))
                RequestItem('review', request, const RequestPending())
              else if (scenario == 'chat.error')
                const ErrorItem('429 · Too many requests')
              else if (scenario == 'chat.streaming' || scenario == 'chat.queue' || scenario == 'chat.goal')
                const AssistantItem('Checking **release notes**…')
              else if (!const {'chat.waiting', 'chat.running', 'chat.work.running'}.contains(scenario))
                const AssistantItem(
                  '## Release checklist\n\n- **Build** complete\n- Review translations\n\n| Platform | Status |\n| --- | --- |\n| Web | Ready |\n| Mobile | Pending |\n\n```dart\nvoid main() => runApp(const App());\n```',
                ),
            ],
  };
  late final goals = <String?, Goal>{
    if (scenario == 'chat.goal')
      'demo': const Goal(
        objective: 'Review the release checklist.',
        status: GoalStatus.active,
        continuations: 2,
        createdAt: 1750000000,
      ),
  };
  late final queues = <String?, QueueChanged>{
    if (scenario == 'chat.queue')
      'demo': const QueueChanged(2, false, [
        QueuedMessage(
          'notes',
          'Compare with last week’s notes.',
          attachments: [ChatAttachment('notes-file', 'notes.md', 'text/markdown', 128, null, null)],
        ),
        QueuedMessage('steps', 'List the next steps.'),
        QueuedMessage('changes', 'Summarize the changes for the release announcement.'),
        QueuedMessage('risks', 'Flag the remaining risks.'),
        QueuedMessage('tests', 'Check the mobile test results.'),
        QueuedMessage('docs', 'Draft a short update for the team.'),
      ]),
  };
  late bool running =
      const {
        'chat.goal',
        'chat.queue',
        'chat.waiting',
        'chat.running',
        'chat.browser',
        'chat.streaming',
        'chat.approval',
        'chat.agents',
        'chat.work.running',
      }.contains(scenario) ||
      scenario.startsWith('chat.request.');
  late final envs = <_Json>[
    for (var i = 1; i <= size(3); i++)
      {
        'name': 'studio-$i',
        'state': i.isOdd && scenario != 'env.offline' && !flags.contains(DemoFlag.offline)
            ? 'connected'
            : 'disconnected',
        'enabled': i != 3,
        'hostname': 'studio-$i',
        'os': 'linux',
        'home': '/home/alex',
        if (scenario == 'chat.new' && i == 1) 'create_dir': true,
        'display_name': scenario == 'env.many' || flags.contains(DemoFlag.longNames)
            ? 'Workspace $i ${'Release candidate ' * 6}'
            : 'Studio $i',
      },
  ]..forEach(_syncMcp);

  /// `mcpServers` saved by each environment's envd, and its last test results.
  late final localMcp = <String, Map<String, _Json>>{
    'studio-1': {
      'filesystem': {
        'command': 'npx',
        'args': ['-y', '@modelcontextprotocol/server-filesystem', '/home/alex'],
      },
      'github': {
        'command': 'github-mcp-server',
        'args': ['stdio'],
        'env': {r'GITHUB_TOKEN': r'${env:GITHUB_TOKEN}'},
      },
      'notes': {
        'command': 'uvx',
        'args': ['mcp-notes'],
        'enabled': false,
      },
    },
    'studio-2': {
      'browser': {
        'command': 'npx',
        'args': ['@playwright/mcp'],
      },
    },
  };
  late final _localErrors = <String, String>{
    'studio-1/github': 'Command or folder not found: github-mcp-server',
  };

  final _checked = <String>{};

  List<_Json> _localStatus(String env) => [
    for (final MapEntry(key: name, value: raw) in (localMcp[env] ?? {}).entries)
      {
        'name': name,
        'transport': raw['url'] == null ? 'stdio' : 'http',
        'state': raw['enabled'] == false
            ? 'off'
            : _localErrors.containsKey('$env/$name')
            ? 'error'
            : 'ready',
        'tools': raw['enabled'] == false || _localErrors.containsKey('$env/$name')
            ? 0
            : _localTools(name).length,
        'error': ?_localErrors['$env/$name'],
        if (raw['enabled'] == false && _checked.contains('$env/$name')) 'tool_names': _localTools(name),
      },
  ];
  static const _dashboards = [
    (
      icon: 'wallet',
      color: 'emerald',
      description: 'Summarize monthly spending by category.',
      tool: 'spending',
    ),
    (
      icon: 'calendar',
      color: 'orange',
      description: 'Find open time on the team calendar.',
      tool: 'availability',
    ),
    (icon: 'heart', color: 'pink', description: 'Review exercise and sleep trends.', tool: 'weeklyStats'),
    (
      icon: 'chart',
      color: 'indigo',
      description: 'Compare release metrics across platforms.',
      tool: 'metrics',
    ),
  ];
  _Json _dashboard(int index, String name) {
    final card = _dashboards[index % _dashboards.length];
    return {
      'id': name,
      'title': name,
      'revision': 1,
      'has_view': false,
      'icon': card.icon,
      'color': card.color,
      'description': card.description,
      'tools': [card.tool],
    };
  }

  late final capsuleRefresh = DemoCapsuleRefresh(scenario);
  late final _capsuleCards = [
    if (scenario.startsWith('capsules.refresh.')) capsuleRefresh.summary,
    for (var i = 0; i < size(1); i++)
      {
        'has_view': true,
        'tools': scenario == 'settings.capsules' ? ['getCount', 'add'] : <String>[],
        'id': 'counter-$i',
        'title': fixtures.name('Counter', i),
        'icon': 'timer',
        'color': 'violet',
        'description': 'Count up or down in custom steps.',
        'revision': 1,
        'browser': false,
        'internet': false,
        'personal_data': false,
      },
  ];
  static List<String> _localTools(String name) => switch (name) {
    'filesystem' => ['read_file', 'write_file', 'list_directory'],
    'browser' => ['browser_navigate', 'browser_click'],
    _ => ['${name}_search', '${name}_read'],
  };

  void _syncMcp(_Json env) {
    final name = env['name'] as String;
    final online = env['state'] == 'connected';
    final status = _localStatus(name);
    env['mcp_config'] = online;
    env['mcp_servers'] = status;
    env['mcp_tools'] = {
      if (online && env['enabled'] == true)
        for (final s in status)
          if (s['state'] == 'ready') s['name']: _localTools(s['name'] as String),
    };
  }

  _Json _localConfig(String env) => {
    'supports_disabled_save': true,
    'servers': localMcp[env] ?? {},
    'status': _localStatus(env),
    'writable': true,
    'path': '/home/alex/.config/unum/envd/mcp.json',
  };

  /// Mirrors envd: changed servers are tested before the file is written.
  http.Response _patchMcp(_Json env, _Json input, http.Response Function(Object, [int]) reply) {
    final name = env['name'] as String;
    final disabled = input['save_disabled'] as _Json?;
    if (disabled != null) input = disabled;
    final servers = Map<String, _Json>.from(localMcp[name] ?? {});
    final set = Map<String, dynamic>.from(input['set'] as Map? ?? {});
    final errors = <String, String>{};
    for (final MapEntry(key: server, value: raw) in set.entries) {
      final command = (raw as Map)['command'] as String?;
      if (disabled != null) {
        if (raw['enabled'] != false) return reply({'error': 'Expected disabled server'}, 400);
        continue;
      }
      if (command?.startsWith('missing') ?? false) {
        errors[server] = 'Command or folder not found: $command';
      }
    }
    if (errors.isNotEmpty && input['allow_errors'] != true) {
      return reply({'error': '${errors.keys.first}: ${errors.values.first}'}, 400);
    }
    for (final server in (input['remove'] as List? ?? const [])) {
      servers.remove(server);
      _localErrors.remove('$name/$server');
    }
    for (final MapEntry(key: server, value: raw) in set.entries) {
      servers[server] = Map<String, dynamic>.from(raw as Map);
      _localErrors.remove('$name/$server');
    }
    for (final server in (input['refresh'] as List? ?? const [])) {
      if (server == 'github') _localErrors.remove('$name/$server');
      _checked.add('$name/$server');
    }
    for (final e in errors.entries) {
      _localErrors['$name/${e.key}'] = e.value;
    }
    localMcp[name] = servers;
    _syncMcp(env);
    return reply(_localConfig(name));
  }

  final _accounts = <_Json>[
    {
      'id': 'demo',
      'email': 'alex@example.test',
      'display_name': 'Alex Kim',
      'has_password': true,
      'has_oidc': true,
      'role': 'admin',
      'status': 'active',
    },
    {
      'id': 'demo-2',
      'email': 'jules@example.test',
      'display_name': 'Jules Lee',
      'has_password': true,
      'has_oidc': false,
      'role': 'user',
      'status': 'active',
    },
    {
      'id': 'demo-3',
      'email': 'sam@example.test',
      'display_name': 'Sam Park',
      'role': 'user',
      'status': 'active',
      'has_password': false,
      'has_oidc': true,
    },
  ];
  late final resources = <String, Object>{
    '/api/me': _accounts.first,
    '/api/admin/users': _accounts,
    '/api/admin/resources': <String, dynamic>{
      'revision': 1,
      'settings': [
        for (final (key, value, low, high, unit) in const [
          ('heapMiB', 256, 32, 4096, 'MiB'),
          ('activeSeconds', 30, 1, 3600, 's'),
          ('wallSeconds', 600, 1, 86400, 's'),
          ('workers', 4, 1, 128, 'count'),
          ('dataCalls', 0, 0, 9007199254740991, 'count'),
          ('toolCalls', 256, 0, 9007199254740991, 'count'),
          ('fetchSeconds', 20, 1, 3600, 's'),
          ('connectSeconds', 5, 1, 3600, 's'),
          ('browserTabs', 12, 1, 256, 'count'),
          ('browserWaitSeconds', 30, 1, 600, 's'),
          ('toolResponseMiB', 8, 1, 12, 'MiB'),
          ('toolTotalMiB', 64, 1, 4096, 'MiB'),
          ('fetchStreams', 8, 1, 9007199254740991, 'count'),
          ('readIdleSeconds', 30, 1, 86400, 's'),
          ('writeIdleSeconds', 30, 1, 86400, 's'),
          ('bridgeIdleSeconds', 120, 1, 86400, 's'),
          ('transferSeconds', 0, 0, 86400, 's'),
        ])
          <String, dynamic>{
            'key': key,
            'value': key == 'heapMiB' ? 512 : value,
            'defaultValue': value,
            'min': low,
            'max': high,
            'unit': unit,
          },
      ],
      'catalog': [
        for (final (key, group, kind, value, reason) in const [
          ('runtime.stack', 'runtime', 'engine', 'QuickJS stack · 2 MiB', 'memory'),
          ('runtime.ipc', 'runtime', 'deferred', 'IPC frame · 16 MiB', 'wire'),
          ('storage.pool', 'storage', 'fixed', 'Core DB pool · PostgreSQL 10', 'memory'),
          ('network.headers', 'network', 'fixed', 'HTTP headers · 32 KiB', 'protocol'),
          ('network.vault', 'network', 'security', 'Vault · HTTPS / TLS only', 'isolation'),
          ('capsule.path', 'capsule', 'fixed', 'Source path · view 200 B / tool 240 B', 'input'),
          ('browser.transfer', 'browser', 'fixed', 'Browser transfer · 90 s / chunk 192 KiB', 'transfer'),
          ('agent.truncate', 'agent', 'deferred', 'Tool output truncation · 24,000 B', 'output'),
          ('scheduler.runtime', 'scheduler', 'fixed', 'Run · 0 or 1–60 min / 3 slots', 'scheduling'),
        ])
          {'key': key, 'group': group, 'kind': kind, 'value': value, 'reason': reason},
      ],
      'recent': [
        {
          'id': 'demo-2',
          'code': 'TOOL_CALL_LIMIT',
          'at': 1798700400000,
          'actual': 257,
          'limit': 256,
          'unit': 'count',
        },
        {
          'id': 'demo-1',
          'code': 'RUNTIME_BUSY',
          'at': 1798699800000,
          'actual': null,
          'limit': null,
          'unit': null,
        },
      ],
    },
    '/api/status': status,
    '/api/envs': envs,
    '/api/conversations': summaries,
    '/api/settings/providers': <String, dynamic>{
      if (!_noDefault)
        'default_model': _allKinds
            ? {'provider': 'go', 'model': _models.first}
            : {'provider': 'demo', 'model': _setup ? 'claude-opus-5-5' : 'demo'},
      'presets': presets,
      'providers': <_Json>[
        if (_allKinds && !_noConnections) ...[
          provider('go', 'OpenCode Go', _preset('opencode-go'))
            ..['model_efforts'] = {_models.first: 'high'}
            ..['automatic_inputs'] = {_models.first: 180000}
            ..['automatic_outputs'] = {_models.first: 8192}
            ..['automatic_windows'] = {
              _models.first: {'window': 200000, 'window_source': 'known'},
            },
          provider('codex', 'OpenAI Codex', _preset('codex')),
          provider('ollama', 'Ollama', _preset('ollama'), key: 'none'),
        ],
        if (!_noConnections)
          provider('demo', 'Unum Demo', {..._preset('custom'), 'base_url': demoOrigin}, key: 'server')
            ..['model_efforts'] = {if (_allKinds) 'demo-fast': 'low'},
      ],
    },
    '/api/settings/chat': <String, dynamic>{
      'defaultSendMode': 'steer',
      'steeringMode': 'all',
      'followUpMode': 'one-at-a-time',
    },
    '/api/settings/features': <String, dynamic>{'notes': 'read_write'},
    '/api/prompts': demoPrompts(),
    '/api/agents/c06840cd-3515-4100-947d-633b039c7ba0/preview': demoAgentPreview(),
    '/api/schedules/unread': 0,
    '/api/agents': AgentProfiles(
      revision: 1,
      defaultId: 'c06840cd-3515-4100-947d-633b039c7ba0',
      globalInstructions: const GlobalInstructions(content: 'Keep answers short. Explain unfamiliar terms.'),
      agents: [
        const AgentProfile(
          id: 'c06840cd-3515-4100-947d-633b039c7ba0',
          name: 'Unum',
          description: 'General-purpose agent for everyday tasks.',
          allowSubagent: true,
          inheritInstructions: true,
        ),
        if (scenario == 'agents.own')
          const AgentProfile(
            id: 'writer',
            name: 'Writing coach',
            description: 'Helps make drafts clearer.',
            instructions: 'Keep my meaning and shorten long sentences.',
            inheritInstructions: false,
          ),
        if (_setup)
          const AgentProfile(
            id: 'reviewer',
            name: 'Reviewer',
            description: 'Checks changes before release.',
            instructions: 'List problems by severity. Quote the affected line.',
            inheritInstructions: false,
            model: ModelSelection('demo', 'gpt-6.2-sol', effort: 'high'),
          ),
      ],
    ).toJson(),
    '/api/settings/policy': ToolPolicy(
      rules: const {'policy.tools', 'agents.permissions', 'mcp.permissions'}.contains(scenario)
          ? {
              'env_exec': 'deny',
              'env_service:*': 'ask',
              'read:${serviceToolKey('service:item-0:', 'list_documents')}': 'auto',
            }
          : {},
      mode: 'auto',
    ).toJson(),
    '/api/settings/skills': {'access': 'read_write'},
    '/api/settings/mcp': {'access': 'manage'},
    '/api/schedules': {
      'settings': {'enabled': true, 'access': 'read_write'},
      'tasks': fixtures.tasks,
    },
    '/api/sessions': fixtures.sessions,
    '/api/devices': [
      for (final (i, session) in fixtures.sessions.take(3).indexed)
        {
          'id': 'connection-$i',
          'session': session['id'],
          'name': session['name'],
          'app_version': '0.1.1',
          if (i == 2) 'update_host': 'studio-1',
          if (i.isEven) 'update_state': i == 0 ? 'current' : 'available',
        },
    ],
    '/api/vault/secrets': fixtures.secrets,
    '/api/skills': fixtures.skills,
    '/api/mcp': fixtures.servers,
    '/api/capsules/-/library': [
      ..._capsuleCards,
      if (!flags.contains(DemoFlag.single))
        for (final (i, name) in fixtures.capsules.indexed) _dashboard(i, name),
    ],
    '/api/capsules': fixtures.capsules,
    for (final id in ['go', 'codex', 'ollama']) '/api/settings/providers/$id/models': _models,
    '/api/settings/providers/demo/models': _setup
        ? ['claude-opus-5-5', 'claude-haiku-4-5', 'gpt-6.2-sol', 'local/qwen']
        : ['demo', 'demo-fast'],
  };

  List<_Json> _olderItems(int start, int before) => [
    for (var i = start; i < before; i++) ...[
      {'type': 'user', 'text': 'Review build #${i + 1}.'},
      {'type': 'assistant', 'text': 'Build #${i + 1} passed all checks.'},
    ],
  ];

  _Json _search(Map<String, String> params) {
    final query = params['q']!.trim().toLowerCase();
    final scope = params['scope']!;
    final offset = int.parse(params['offset']!);
    final items = <_Json>[];
    final more = <String>{};

    final limit = scope == 'all' ? 3 : 20;
    final totals = <String, int>{};
    bool matches(String text) => query.split(RegExp(r'\s+')).every(text.toLowerCase().contains);
    void add(
      String kind,
      String id,
      String title, {
      String detail = '',
      String body = '',
      String? project,
      int? index,
      int count = 0,
    }) {
      if (scope != 'all' && scope != kind) return;
      if (!matches(title) && !matches(detail) && !matches(body)) return;
      final position = totals[kind] ?? 0;
      totals[kind] = position + 1;
      if (position < offset) return;
      if (position >= offset + limit) {
        more.add(kind);
        return;
      }
      items.add({
        'kind': kind,
        'id': id,
        'title': title,
        'detail': detail,
        'snippet': body.replaceAll(RegExp(r'\s+'), ' '),
        'project': project,
        'index': index,
        'count': count,
      });
    }

    for (final chat in summaries) {
      final id = chat['id'];
      final messages = <String>[
        if (scenario == 'chat.history' && id == 'demo')
          for (final row in _olderItems(0, 50)) row['text'],
        for (final item in history[id] ?? const <TranscriptItem>[])
          switch (item) {
            UserItem(:final text) || AssistantItem(:final text) => text,
            _ => '',
          },
      ];
      final found = messages.indexed.where((m) => query.isNotEmpty && matches(m.$2)).toList();
      add(
        'chat',
        id,
        chat['title'],
        project: chat['project'],
        body: found.lastOrNull?.$2 ?? '',
        index: found.lastOrNull?.$1,
        count: found.length,
      );
    }
    for (final note in fixtures.notes) {
      add('note', note['id'], note['title'], body: note['content'], project: note['project_id']);
    }
    for (final transfer in fixtures.files) {
      final file = transfer['file'];
      add('file', file['id'], file['name'], detail: transfer['title']);
    }
    for (final project in projects) {
      add('project', project['id'], project['name'], detail: project['path']);
    }
    for (final name in fixtures.capsules) {
      add('capsule', name, name);
    }
    for (final skill in fixtures.skills) {
      add('skill', skill['id'], skill['name'], detail: skill['description'], body: skill['body']);
    }
    for (final task in fixtures.tasks) {
      final definition = task['definition'];
      add('schedule', task['id'], definition['name'], body: definition['action']['prompt']);
    }
    for (final env in envs) {
      add('env', env['name'], env['display_name'] ?? env['name'], detail: env['name']);
    }
    for (final server in fixtures.servers) {
      add('mcp', server['id'], server['title'], detail: server['name']);
    }
    return {'items': items, 'more': more.toList()};
  }

  Future<http.Response> _handle(http.Request request) async {
    final path = request.url.path;
    final method = request.method;
    http.Response reply(Object data, [int code = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      code,
      request: request,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
    if (path != '/api/schedules/unread' && !path.startsWith('/api/attachments/')) {
      final code = await gate.consume();
      if (code == 0) throw http.ClientException('Demo · offline');
      if (code != null) return reply({'error': 'Demo · HTTP $code'}, code);
    }
    if (method == 'GET' && path == '/api/search') return reply(_search(request.url.queryParameters));
    if (scenario == 'chat.history' && path == '/api/conversations/demo/items') {
      final before = int.parse(request.url.queryParameters['before']!) ~/ 2;
      final start = (before - 25).clamp(0, before);
      return reply({'item_start': start * 2, 'turn_start': start, 'items': _olderItems(start, before)});
    }
    if (path == listPath(scenario) && (method == 'GET' || path == '/api/notes/search')) {
      if (flags.contains(DemoFlag.loading)) return Completer<http.Response>().future;
      if (flags.contains(DemoFlag.error)) return reply({'error': 'Demo · HTTP 503'}, 503);
    }
    _Json body() => jsonDecode(request.body) as _Json;
    if (method == 'PUT' && path == '/api/admin/resources') {
      final current = resources[path] as _Json;
      final input = body();
      if (input['revision'] != current['revision']) return reply({'error': 'Conflict'}, 409);
      final values = input['values'] as _Json;
      final rows = (current['settings'] as List).cast<_Json>();
      if (rows.any((row) => values[row['key']] is! int)) return reply({'error': 'Incomplete'}, 400);
      return reply(
        resources[path] = <String, dynamic>{
          ...current,
          'revision': (current['revision'] as int) + 1,
          'settings': [
            for (final row in rows) {...row, 'value': values[row['key']]},
          ],
        },
      );
    }
    if (method == 'PATCH' && (path == '/api/me' || path.startsWith('/api/admin/users/'))) {
      final user = path == '/api/me'
          ? _accounts.first
          : _accounts.singleWhere((user) => user['id'] == request.url.pathSegments.last);
      user.addAll(body());
      return reply(user);
    }
    if (method == 'POST' && path == '/api/admin/users') {
      final input = body();
      final user = <String, dynamic>{
        'id': 'demo-${_accounts.length + 1}',
        'has_password': true,
        'has_oidc': false,
        'status': 'active',
        for (final key in ['email', 'display_name', 'role']) key: input[key],
      };
      _accounts.add(user);
      return reply(user);
    }
    if (path.startsWith('/api/admin/users/')) {
      if (method == 'POST' && path.endsWith('/password-reset')) return reply({'code': 'demo-only'});
      if (method == 'DELETE' && path.endsWith('/sessions')) return http.Response('', 204, request: request);
    }
    if (method == 'POST' && path == '/api/auth/reset') return http.Response('', 204, request: request);
    if (scenario == 'chat.new' &&
        envs.any((e) => e['name'] == 'studio-1' && e['enabled'] == true && e['state'] == 'connected')) {
      String prefix(String parent) => parent == '/' ? '/' : '$parent/';
      final params = request.url.queryParameters;
      if (method == 'GET' && path == '/api/envs/studio-1/dir') {
        final parent = params['path']!;
        if (!_folders.contains(parent)) return reply({'error': 'Unknown folder'}, 404);
        final start = prefix(parent);
        return reply([
          for (final folder in _folders)
            if (folder.startsWith(start) && folder != parent && folder.lastIndexOf('/') == start.length - 1)
              {'name': folder.split('/').last, 'hidden': folder.startsWith('.', start.length)},
        ]);
      }
      if (method == 'GET' && path == '/api/envs/studio-1/search-dirs') {
        final query = params['query']!.toLowerCase();
        return reply({
          'paths': [
            for (final folder in _folders)
              if (folder != '/' &&
                  (params['hidden'] == 'true' || !folder.contains('/.')) &&
                  folder.split('/').last.toLowerCase().contains(query))
                folder,
          ],
          'truncated': false,
        });
      }
      if (method == 'POST' && path == '/api/projects') {
        final input = body();
        final name = (input['name'] as String).trim();
        var folder = input['path'] as String;
        if (input['env'] != 'studio-1' || !_folders.contains(folder)) {
          return reply({'error': 'Unknown folder'}, 404);
        }
        if (name.isEmpty || name.runes.length > 80) return reply({'error': 'Invalid name'}, 400);
        if (input['create_folder'] == true) {
          if (name == '.' || name == '..' || name.contains(RegExp(r'[/\\\x00]'))) {
            return reply({'error': 'Invalid folder name'}, 400);
          }
          folder = '${prefix(folder)}$name';
          if (!_folders.add(folder)) return reply({'error': 'Folder already exists'}, 409);
        } else if (projects.any((p) => p['path'] == folder)) {
          return reply({'error': 'Folder already registered'}, 409);
        }
        final project = {
          'id': 'project-${projects.length + 1}',
          'name': name,
          'env': 'studio-1',
          'path': folder,
        };
        projects.add(project);
        return reply(project);
      }
    }
    if (request.url.pathSegments case ['api', 'capsules', final name]
        when fixtures.capsules.contains(name) && method == 'GET') {
      return reply({
        'name': name,
        ..._dashboard(fixtures.capsules.indexOf(name), name),
        'source_id': name,
        'revision': 1,
        'manifest': {'tools': <String, dynamic>{}},
        'files': {'capsule.json': '{"tools":{}}', 'index.js': 'export default () => ({});'},
      });
    }
    if (request.url.pathSegments case ['api', 'capsules', final id, 'permissions'] when method == 'PUT') {
      final card = _capsuleCards.firstWhere((p) => p['id'] == id);
      if (card['revision'] != body()['revision']) return reply({'error': 'Capsule changed'}, 409);
      final input = body();
      card['revision'] = (card['revision'] as int) + 1;
      if (input['browser'] case bool granted) card['browser'] = granted;
      if (input['refresh'] case bool granted) card['refresh'] = granted;
      return reply({});
    }
    if (request.url.pathSegments case ['api', 'capsules', 'sales', final action]
        when scenario.startsWith('capsules.refresh.')) {
      final card = capsuleRefresh.summary;
      if (action == 'refresh') {
        final revision = method == 'POST'
            ? body()['revision']
            : int.parse(request.url.queryParameters['revision']!);
        if (revision != card['revision']) return reply({'error': 'Capsule changed'}, 409);
        if (card['refresh'] != true) return reply({'error': 'Refresh not granted'}, 403);
        return reply(method == 'POST' ? capsuleRefresh.start() : capsuleRefresh.read());
      }
      if (action == 'browser') {
        if (method == 'GET') return reply(capsuleRefresh.bundle());
        return reply({
          'revision': card['revision'],
          'response': {
            'status': 200,
            'content_type': 'application/json',
            'body': jsonEncode(capsuleRefresh.page()),
          },
        });
      }
    }
    if (request.url.pathSegments case ['api', 'capsules', final id, 'run'] when method == 'POST') {
      if (!_capsuleCards.any((card) => card['id'] == id)) return reply({'error': 'Unknown capsule'}, 404);
      final input = body();
      final fields = input['fields'] as Map;
      final revision = _capsuleCards.firstWhere((p) => p['id'] == id)['revision'];
      if (input['revision'] != revision) return reply({'error': 'Capsule changed'}, 409);
      var count = int.tryParse(fields['count'] as String? ?? '') ?? 3;
      if (fields.isNotEmpty) {
        final step = int.tryParse(fields['Step'] as String) ?? 1;
        count += fields['action'] == 'add' ? step : -step;
      }
      return reply({
        'revision': revision,
        'html':
            '''
<h1>Count: $count</h1>
<p>Choose a <strong>step</strong> to adjust the counter.</p>
<form><input type="hidden" name="count" value="$count"><input type="text" name="Step" value="1">
<button name="action" value="add">Add</button>
<button name="action" value="subtract">Subtract</button></form>''',
      });
    }
    if (method == 'GET') {
      final segments = request.url.pathSegments;
      if (path.startsWith('/api/projects/') && segments.length >= 3) {
        final id = segments[2];
        final project = projects.where((p) => p['id'] == id).firstOrNull;
        if (project == null) return reply({}, 404);
        if (segments.length == 3) return reply(project);
        if (segments.length == 4 && segments.last == 'conversation-count') {
          return reply(summaries.where((c) => c['project'] == id).length);
        }
      }
      if (path == '/api/projects' || path == '/api/conversations/page') {
        final params = request.url.queryParameters;
        final directory = path == '/api/projects';
        final scope = params['project'];
        final limit = int.tryParse(params['limit'] ?? (directory ? '100' : '50'));
        final start = int.tryParse(params['cursor'] ?? '0');
        if (limit == null || limit <= 0 || start == null || start < 0) {
          return reply({'error': 'Invalid page'}, 400);
        }
        final rows = directory
            ? projects
            : summaries.where((c) => c['is_main'] != true && c['project'] == scope).toList();
        return reply({
          if (!directory && scope == null && start == 0)
            'main': ?summaries.where((c) => c['is_main'] == true).firstOrNull,
          'items': rows.skip(start).take(limit).toList(),
          if (start + limit < rows.length) 'next_cursor': '${start + limit}',
        });
      }
    }
    if (path == '/api/conversations/archived/count') {
      final params = request.url.queryParameters;
      final days = int.tryParse(params['days'] ?? '');
      if (days == null) {
        return reply(archives.where((a) => a['conversation']['project'] == params['project']).length);
      }
      final cutoff = DateTime.now().millisecondsSinceEpoch ~/ 1000 - days * 86400;
      return reply(archives.where((a) => (a['archived_at'] as int) <= cutoff).length);
    }
    if (path == '/api/conversations/archived') {
      final params = request.url.queryParameters;
      final q = (params['q'] ?? '').toLowerCase();
      final start = int.parse(params['cursor'] ?? '0');
      final limit = int.parse(params['limit'] ?? '50');
      final matches = archives.where((a) {
        final chat = a['conversation'] as _Json;
        final project = projects.where((p) => p['id'] == chat['project']).firstOrNull;
        return (chat['title'] as String).toLowerCase().contains(q) ||
            (project?['name'] as String? ?? '').toLowerCase().contains(q);
      }).toList();
      return reply({
        'days': archiveDays,
        'conversations': matches.skip(start).take(limit).toList(),
        if (start + limit < matches.length) 'next_cursor': '${start + limit}',
      });
    }
    if (method == 'PUT' && path == '/api/conversations/retention') {
      archiveDays = body()['days'] as int;
      if (archiveDays > 0) {
        archives.removeWhere(
          (a) =>
              (a['archived_at'] as int) <=
              DateTime.now().millisecondsSinceEpoch ~/ 1000 - archiveDays * 86400,
        );
      }
      return reply({});
    }
    if (path.startsWith('/api/conversations/') && request.url.pathSegments.length == 4) {
      final id = request.url.pathSegments[2];
      if (path.endsWith('/files')) {
        final files = <String, ChatAttachment>{};
        for (final item in history[id] ?? const <TranscriptItem>[]) {
          if (item is UserItem) {
            for (final file in item.attachments) {
              files[file.id] = file;
            }
          }
          if (item is AssistantAttachmentItem) files[item.file.id] = item.file;
        }
        final items = [
          for (final file in files.values)
            if (file.removal == null)
              {
                'id': file.id,
                'name': file.name,
                'mime': file.mime,
                'size': file.size,
                'width': ?file.width,
                'height': ?file.height,
              },
        ];
        final params = request.url.queryParameters;
        final limit = int.parse(params['limit'] ?? '60');
        final anchor = items.indexWhere((f) => f['id'] == params['around']);
        final cursor = params['cursor'] ?? '';
        final backwards = cursor.startsWith('before:');
        final end = backwards ? int.parse(cursor.substring(7)) : items.length;
        final start = backwards
            ? (end - limit).clamp(0, end)
            : int.tryParse(cursor) ?? (anchor - limit ~/ 2).clamp(0, end);
        return reply({
          'items': items.take(end).skip(start).take(limit).toList(),
          'start': start,
          'total': items.length,
          if (start > 0) 'previous_cursor': 'before:$start',
          if (start + limit < items.length) 'next_cursor': '${start + limit}',
        });
      }
      if (path.endsWith('/summary')) {
        final item = summaries.where((s) => s['id'] == id).firstOrNull;
        return item == null ? reply({}, 404) : reply(item);
      }
      final archived = archives.where((a) => a['conversation']['id'] == id).firstOrNull;
      if (path.endsWith('/archive') && method == 'GET' && archived != null) {
        return reply({
          'item_start': 0,
          'turn_start': 0,
          'items': [
            {'type': 'user', 'text': 'Summarize the review.'},
            {'type': 'assistant', 'text': 'The release checklist is complete.'},
          ],
        });
      }
      if (path.endsWith('/archive') && method == 'POST') {
        final chat = summaries.firstWhere((s) => s['id'] == id);
        archives.insert(0, {
          'conversation': chat,
          'archived_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        });
        summaries.remove(chat);
        return reply({});
      }
      if (path.endsWith('/restore') && method == 'POST' && archived != null) {
        summaries.add(archived['conversation'] as _Json);
        archives.remove(archived);
        return reply({});
      }
    }
    if (method == 'GET' && path == '/api/files') {
      final params = request.url.queryParameters;
      final limit = int.parse(params['limit'] ?? '60');
      final start = int.parse(params['cursor'] ?? '0');
      final q = (params['q'] ?? '').toLowerCase();
      final filters = (params['filters'] ?? '').split(',').toSet();
      final types = filters.intersection({'image', 'audio', 'video', 'archive', 'document', 'other'});
      final matches = fixtures.files
          .where(
            (t) =>
                !filters.contains(t['received'] == true ? 'sent' : 'received') &&
                (!filters.contains('kept') || t['kept'] == true) &&
                !filters.contains('soon') &&
                !filters.contains('deleted') &&
                (types.isEmpty || types.contains('image')) &&
                ('${t['file']['name']}'.toLowerCase().contains(q) ||
                    '${t['title']}'.toLowerCase().contains(q)),
          )
          .toList();
      final summary = params['summary'] == 'true';
      return reply({
        ...fixtures.timeline,
        'matches': matches.length,
        'transfers': [
          if (!summary)
            for (final t in matches.skip(start).take(limit)) {...t, 'transfer_id': t['file']['id']},
        ],
        if (!summary && start + limit < matches.length) 'next_cursor': '${start + limit}',
      });
    }
    if (scenario == 'chat.html' &&
        method == 'GET' &&
        path == '/api/attachments/${architectureAttachment.id}') {
      return http.Response.bytes(
        architectureBytes,
        200,
        request: request,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    }
    if (method == 'GET' && path.startsWith('/api/attachments/')) {
      final data = captureFiles[request.url.pathSegments.last];
      if (data != null) return http.Response.bytes(data, 200, request: request);
    }
    if (method == 'GET' && path == '/api/attachments/summary') return http.Response('Summary', 200);
    if (method == 'GET' && path == '/api/attachments/report') {
      return http.Response('# Release review', 200, request: request);
    }
    if (method == 'GET' &&
        (path.startsWith('/api/attachments/preview-') ||
            const {'/api/attachments/cover', '/api/attachments/chart'}.contains(path))) {
      return http.Response.bytes(previewBytes, 200, request: request, headers: {'content-type': 'image/png'});
    }
    if (method == 'GET' && path == '/api/settings/providers/demo/options' && _setup) {
      return reply({
        'efforts': switch (request.url.queryParameters['model']) {
          'claude-opus-5-5' || 'gpt-6.2-sol' => ['low', 'medium', 'high', 'xhigh', 'max'],
          'local/qwen' => null,
          _ => <String>[],
        },
        'default_effort': null,
      });
    }
    if ((method != 'GET' || (path.endsWith('/options') && !resources.containsKey(path))) &&
        (path.startsWith('/api/settings/providers') || path.startsWith('/api/llm/connections'))) {
      return _connections(method, request.url.pathSegments, request.body.isEmpty ? const {} : body(), reply);
    }
    if (method == 'GET' && path == '/api/schedules') {
      final params = request.url.queryParameters;
      final start = int.parse(params['cursor'] ?? '0');
      final rows = fixtures.tasks
          .where((row) {
            final t = ScheduledTask.fromJson(row);
            return (params['id'] == null || params['id'] == t.id) &&
                (params['state'] == null || params['state'] == t.state) &&
                t.name.toLowerCase().contains((params['q'] ?? '').toLowerCase());
          })
          .skip(start)
          .take(31)
          .toList();
      return reply({
        'settings': (resources[path] as _Json)['settings'],
        'tasks': rows.take(30).toList(),
        if (rows.length > 30) 'next_cursor': '${start + 30}',
      });
    }
    if (request.url.pathSegments case ['api', 'browser', 'profiles', ...final rest]) {
      final profiles = _browserProfiles;
      final profile = profiles.where((p) => p['id'] == rest.firstOrNull).firstOrNull;
      switch ((method, rest)) {
        case ('GET', []):
          return reply(profiles);
        case ('POST', []):
          final added = <String, dynamic>{'id': 'new-${profiles.length}', ...body(), 'logins': <_Json>[]};
          profiles.add(added);
          return reply(added);
        case ('PUT', [_]) when profile != null:
          profile['name'] = body()['name'];
          profile['description'] = body()['description'];
        case ('DELETE', [_]):
          profiles.remove(profile);
        case ('DELETE', [_, 'logins', final id]) when profile != null:
          (profile['logins'] as List).removeWhere((login) => login['id'] == id);
        case ('POST', [_, 'reset']) when profile != null:
          if (body()['unlink'] == true) (profile['logins'] as List).clear();
        default:
          return reply({'error': 'Unknown browser profile operation'}, 404);
      }
      return http.Response('', 204, request: request);
    }
    if (scenario == 'chat.browser' && method == 'GET') {
      if (path == '/api/conversations/demo/browser/main') {
        return reply({'jpeg_base64': base64Encode(previewBytes)});
      }
      if (path == '/api/conversations/demo/browser/docs') {
        return reply({'error': 'protected page'}, 409);
      }
    }
    if (scenario == 'chat.browser' && path == '/api/conversations/demo/browser') {
      return reply([
        for (final tab in ['main', 'docs', 'blank', 'blocked'])
          {
            'id': tab,
            'tab': tab,
            'profile': 'studio',
            'profile_name': 'Studio',
            'origin': tab == 'blank' ? '' : 'https://demo.example',
            if (tab == 'blocked') 'blocked_origin': 'https://other.example',
            'manual': false,
            'activity': ['open', 'read'],
          },
      ]);
    }
    if (method == 'GET' && path == '/api/settings/policy/tools') {
      return reply(
        demoPolicyTools(
          ToolPolicy.fromJson(resources['/api/settings/policy'] as _Json),
          servers: (resources['/api/mcp'] as List).map((s) => McpServerInfo.fromJson(s as _Json)),
          capsules: (resources['/api/capsules/-/library'] as List).map(CapsuleSummary.fromJson),
        ),
      );
    }
    if (method == 'GET' && resources.containsKey(path)) {
      if (path == '/api/capsules/-/library' && request.url.hasQuery) {
        final params = request.url.queryParameters;
        final rows = (resources[path] as List).cast<_Json>();
        if (params['tools'] == 'true') {
          return reply(rows.where((row) => (row['tools'] as List).isNotEmpty).toList());
        }
        final id = params['id'];
        final q = (params['q'] ?? '').trim().toLowerCase();
        final offset = int.tryParse(params['cursor'] ?? '') ?? 0;
        final limit = int.tryParse(params['limit'] ?? '') ?? 48;
        final items = rows
            .where((row) {
              if (id != null) return row['id'] == id;
              return [
                'title',
                'description',
              ].any((key) => (row[key] as String? ?? '').toLowerCase().contains(q));
            })
            .skip(offset)
            .take(limit + 1)
            .toList();
        return reply({
          'items': items.take(limit).toList(),
          if (items.length > limit) 'next_cursor': '${offset + limit}',
        });
      }
      if (path == '/api/devices' && scenario == 'env.hosts-error') {
        return reply({'error': 'Demo · HTTP 503'}, 503);
      }
      if (path == '/api/envs') {
        if (scenario == 'env.loading') return Completer<http.Response>().future;
        if (scenario == 'env.error') return reply({'error': 'Demo · HTTP 503'}, 503);
      }
      return reply(resources[path]!);
    }
    if (method == 'POST') {
      switch (path) {
        case '/api/auth/login':
        case '/api/setup':
          return reply({'token': 'demo'});
        case '/api/setup/check':
          return reply({});
        case '/api/notes/search':
          final input = body();
          final query = (input['query'] as String).toLowerCase();
          final found = fixtures.notes
              .where((n) => n['title'].toString().toLowerCase().contains(query))
              .skip(input['offset'] as int);
          return reply({'results': found.take(30).toList(), 'has_more': found.length > 30});
        case '/api/notes':
          final note = body();
          fixtures.notes.removeWhere((n) => n['id'] == note['id']);
          fixtures.notes.insert(0, {
            ...note,
            'id': note['id'] ?? 'note-${++nextId}',
            'revision': (note['revision'] ?? 0) + 1,
          });
          return reply({});
        case '/api/envs':
          final env = {...body(), 'state': 'disconnected'};
          if (envs.any((e) => e['name'] == env['name'])) return reply({'error': 'Demo · HTTP 409'}, 409);
          envs.add(env);
          return reply({'env': env, 'pairing_token': 'DEMO'});
      }
    }
    if (method == 'DELETE' && path == '/api/prompts') {
      return reply(resources[path] = resetDemoPrompts(resources[path] as _Json));
    }
    if (method == 'PUT' && path == '/api/diagnostics') return reply({});
    if (method == 'PUT' && path == '/api/prompts') {
      final (code, data) = saveDemoPrompts(resources[path] as _Json, body());
      if (code == 200) resources[path] = data;
      return reply(data, code);
    }
    if (method == 'PUT' && (path == '/api/agents' || path == '/api/settings/policy')) {
      final input = body();
      final revision = (resources[path] as _Json)['revision'] as int;
      if (input['revision'] != revision) return reply({'error': 'Demo · HTTP 409'}, 409);
      resources[path] = {...input, 'revision': revision + 1};
      return reply(resources[path]!);
    }
    if (method == 'PUT' && const {'/api/settings/skills', '/api/settings/mcp'}.contains(path)) {
      return reply(resources[path] = body());
    }
    if (method == 'PATCH' && (path == '/api/settings/features' || path == '/api/settings/chat')) {
      final settings = resources[path] as _Json;
      return reply(settings..addAll(body()));
    }
    if (method == 'POST' && path.startsWith('/api/devices/') && path.endsWith('/update')) {
      return reply({'ok': true});
    }
    final parts = request.url.pathSegments;
    if (parts case ['api', 'schedules', final id] when method == 'GET') {
      final row = fixtures.tasks.where((task) => task['id'] == id).firstOrNull;
      if (row == null) return reply({'error': 'Unknown schedule'}, 404);
      final params = request.url.queryParameters;
      final offset = 33 - int.parse(params['before'] ?? '33');
      final limit = int.parse(params['limit'] ?? '30');
      return reply(fixtures.scheduleHistory(ScheduledTask.fromJson(row), offset, limit));
    }
    if (parts.length >= 3) {
      if (parts[1] == 'vault' && parts.last == 'usage' && method == 'GET') return reply([]);
      final rows = switch (parts[1]) {
        'skills' => fixtures.skills,
        'mcp' => fixtures.servers,
        'sessions' => fixtures.sessions,
        'notes' => fixtures.notes,
        'vault' when parts.length == 4 && parts[2] == 'secrets' => fixtures.secrets,
        _ => null,
      };
      if (rows != null) {
        final row = rows.where((r) => r['id'] == parts[parts[1] == 'vault' ? 3 : 2]).firstOrNull;
        if (row != null) {
          if (method == 'DELETE') return reply(rows.remove(row));
          if (method == 'GET') return reply(row);
          if (method == 'PUT' && parts.last == 'enabled') {
            row['enabled'] = body()['enabled'];
            if (parts[1] == 'mcp') row['status'] = row['enabled'] ? row['connection'] : 'disabled';
            return reply(row);
          }
          if (method == 'POST' && parts[1] == 'mcp' && parts.last == 'refresh') return reply(row);
          if ((method == 'PUT' || method == 'PATCH') && parts[1] == 'vault') {
            final change = body();
            row['name'] = change['name'];
            if (method == 'PUT') {
              row['origins'] = change['origins'];
              final fields = change['fields'] as Map;
              if (fields.isNotEmpty) row['fields'] = fields.keys.toList();
            }
            return reply(row);
          }
        }
      }
      if (parts[1] == 'files') {
        if (method == 'PUT' && parts.last == 'retention') {
          fixtures.retention = body()['days'] as int;
          return reply({});
        }
        final transfer = fixtures.files.where((t) => t['file']['id'] == parts.last).firstOrNull;
        if (transfer != null) {
          if (method == 'GET') return reply(transfer);
          if (method == 'DELETE') return reply(fixtures.files.remove(transfer));
          if (method == 'PUT') {
            transfer['kept'] = body()['kept'];
            return reply({});
          }
        }
      }
    }
    if (path.startsWith('/api/envs/')) {
      final env = envs.where((e) => e['name'] == request.url.pathSegments[2]).firstOrNull;
      if (env != null && request.url.pathSegments.length == 4 && request.url.pathSegments[3] == 'mcp') {
        if (env['enabled'] != true) return reply({'error': 'environment ${env['name']} is disabled'}, 403);
        if (env['state'] != 'connected') {
          return reply({'error': 'environment ${env['name']} is not connected'}, 503);
        }
        if (method == 'GET') return reply(_localConfig(env['name'] as String));
        if (method == 'PATCH') return _patchMcp(env, body(), reply);
      }
      if (env != null) {
        if (method == 'PUT') return reply(env..addAll(body()));
        if (method == 'DELETE') return reply(envs.remove(env));
      }
    }
    if (method == 'DELETE' && path.startsWith('/api/conversations/')) {
      final id = request.url.pathSegments.last;
      summaries.removeWhere((s) => s['id'] == id);
      archives.removeWhere((a) => a['conversation']['id'] == id);
      history.remove(id);
      return reply({});
    }
    // No passthrough, including for endpoints added in future releases.
    return reply({'error': 'Demo · $method $path (501)'}, 501);
  }
}

class _DemoChat extends ChatConnection {
  _DemoChat(super.config, void Function()? received, this.store) : super.transport(onReceive: received);
  final DemoBackend store;
  final _stream = StreamController<CoreEvent>.broadcast();
  String? id;
  String? _project;
  int _turn = 0;
  @override
  Stream<CoreEvent> get events => _stream.stream;
  @override
  Future<void> connect() async {}
  @override
  void ping() => onReceive?.call();
  @override
  void usage({required int requestId, ModelSelection? selection}) => _stream.add(
    ContextUsage.fromJson(
      {
        'model': selection?.model ?? 'demo',
        'window': 128000,
        'fixed': 3000,
        'history': 94000,
        'budget': 125000,
        'summary': 0,
        'compact_at': 112500,
      },
      id: id,
      revision: 0,
      requestId: requestId,
    ),
  );
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    _turn++;
    this.id = id;
    _project = project;
    _stream.add(
      Opened(
        id,
        List.of(store.history[id] ?? []),
        resultSeq: store.resultSequences[id] ?? 0,
        goal: store.goals[id],
        itemStart: store.scenario == 'chat.history' && id == 'demo' ? 100 : 0,
        turnStart: store.scenario == 'chat.history' && id == 'demo' ? 50 : 0,
        running: id == 'demo'
            ? store.running
            : const {'build', 'review', 'audit', 'translations'}.contains(id),
        revision: 0,
        requestId: requestId,
      ),
    );
    _stream.add(_queue);
    usage(requestId: requestId, selection: selection);
  }

  QueueChanged get _queue => store.queues[id] ?? const QueueChanged(0, false, []);
  void _publish(List<QueuedMessage> items, bool paused) {
    _stream.add(store.queues[id] = QueueChanged(_queue.revision + 1, paused, items));
  }

  @override
  void queueAdd(QueuedMessage message) {
    if (message.interrupt && id != null && !_queue.paused) {
      _stream.add(QueueAck(message.id));
      _resolve(const RequestCancelled());
      final items = store.history[id!] ??= [];
      final item = UserItem(message.text, attachments: message.attachments);
      items.add(item);
      _stream.add(QueueApplied(message.id, item, false));
      unawaited(_answer(message.text, items, ++_turn));
      return;
    }
    _publish([..._queue.pending, message], _queue.paused);
    _stream.add(QueueAck(message.id));
  }

  @override
  void queueChange(QueueChange change) {
    final items = [..._queue.pending];
    var paused = _queue.paused;
    final index = items.indexWhere((item) => item.id == change.id);
    switch (change.action) {
      case QueueAction.beginEdit:
        _stream.add(QueueEditing(change.id!));
        return;
      case QueueAction.cancelEdit:
        return;
      case QueueAction.pause:
        paused = true;
      case QueueAction.resume:
        paused = false;
      case QueueAction.remove:
        items.removeAt(index);
      case QueueAction.move:
        items.insert(change.index!, items.removeAt(index));
      case QueueAction.edit || QueueAction.steer:
        final old = items[index];
        items[index] = QueuedMessage(
          old.id,
          change.text ?? old.text,
          attachments: old.attachments,
          steer: old.steer || change.action == QueueAction.steer,
        );
    }
    _publish(items, paused && items.isNotEmpty);
  }

  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) {
    if (id == null) {
      id = 'demo-${++store.nextId}';
      final summary = store.summary(id!, text);
      if (_project != null) summary['project'] = _project;
      store.summaries.insert(0, summary);
      _stream.add(Created(ConversationSummary.fromJson(summary)));
    }
    final items = store.history[id!] ??= [];
    items.add(UserItem(text, attachments: attachments));
    unawaited(_answer(text, items, ++_turn));
  }

  Future<void> _answer(String text, List<TranscriptItem> items, int turn) async {
    final code = await store.gate.consume();
    if (_stream.isClosed || turn != _turn) return;
    if (code != null) {
      final error = code == 0 ? 'Demo · offline' : 'Demo · HTTP $code';
      items.add(ErrorItem(error));
      _stream.add(CoreError(error));
      return;
    }
    if (store.goals[id] case final goal? when goal.status == GoalStatus.active) {
      _stream.add(
        GoalChanged(
          store.goals[id] = Goal(
            id: goal.id,
            objective: goal.objective,
            status: GoalStatus.completed,
            continuations: goal.continuations,
            createdAt: goal.createdAt,
          ),
        ),
      );
    }
    final answer = '**Demo** · $text';
    items.add(AssistantItem(answer));
    _stream
      ..add(const AssistantStart())
      ..add(AssistantDelta(answer))
      ..add(TurnDone(resultSeq: _completeTurn()));
  }

  int _completeTurn() => store.resultSequences.update(id!, (seq) => seq + 1, ifAbsent: () => 1);

  void _resolve(RequestState state) {
    if (id == null) return;
    _turn++;
    final items = store.history[id] ?? [];
    final index = items.indexWhere((item) => item is RequestItem && item.state is RequestPending);
    if (index >= 0) {
      final item = items[index] as RequestItem;
      items[index] = RequestItem(item.id, item.request, state);
      _stream.add(RequestUpdated(item.id, state));
    }
    if (id == 'demo') store.running = false;
    _stream.add(TurnDone(resultSeq: _completeTurn(), stopped: state is RequestCancelled));
  }

  @override
  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) =>
      _resolve(const RequestApproved());
  @override
  void deny(String request) => _resolve(const RequestDenied());
  @override
  void choose(String request, int option) => _resolve(RequestChosen(option));
  @override
  void answer(String request, List<QuestionAnswer> answers) => _resolve(RequestReplied(answers));
  @override
  void dismiss(String request) => _resolve(const RequestDismissed());
  @override
  void stop() {
    if (_queue.pending.isNotEmpty) _publish(_queue.pending, true);
    _resolve(const RequestCancelled());
  }

  @override
  void execute(ChatCommand command, String instructions, ModelSelection? selection, {Goal? replaceGoal}) {
    if (command != ChatCommand.goal) {
      _stream.add(CommandResult('Demo · ${command.name}'));
      return;
    }
    final action = GoalAction.parse(instructions);
    final old = store.goals[id];
    if (action == GoalAction.clear || action == GoalAction.pause) {
      if (action == GoalAction.clear) {
        store.goals.remove(id);
      } else if (old != null) {
        store.goals[id] = Goal(
          id: old.id,
          objective: old.objective,
          status: GoalStatus.paused,
          createdAt: old.createdAt,
          continuations: old.continuations,
          reason: 'Paused by user',
        );
      }
      _stream.add(GoalChanged(store.goals[id]));
      if (old?.status == GoalStatus.active) stop();
      return;
    }
    if (action == GoalAction.resume && old == null) {
      _stream.add(CommandResult('No goal to resume.'));
      return;
    }
    if (replaceGoal != null && !identical(replaceGoal, old)) {
      _stream.add(CommandResult('Goal changed during confirmation'));
      return;
    }
    if (action == null && old != null && old.status != GoalStatus.completed && replaceGoal == null) {
      _stream.add(CommandResult('Replacing an unfinished goal requires user confirmation'));
      return;
    }
    send(action == null ? instructions : '/goal resume');
    _stream.add(
      GoalChanged(
        store.goals[id] = Goal(
          id: action == null ? const Uuid().v4() : old?.id,
          objective: action == null ? instructions : old!.objective,
          status: GoalStatus.active,
          continuations: 0,
          createdAt: action == null ? 1750000000 : old!.createdAt,
        ),
      ),
    );
  }

  @override
  Future<void> close() => _stream.close();
}
