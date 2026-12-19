import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../core_client.dart';
import '../session.dart';

const demoOrigin = 'https://demo.invalid';

/// Replacing this session resets the whole fixture, including query caches.
class DemoSession extends AppSession {
  DemoSession(String scenario, String route, AppStage start) : backend = DemoBackend(scenario), super.demo() {
    initialRoute = Uri(path: route, queryParameters: {'demo': scenario}).toString();
    config = CoreConfig(
      baseUrl: demoOrigin,
      token: start == AppStage.ready ? 'demo' : null,
      backend: backend,
    );
    status = ServerStatus.fromJson({...backend.status, 'configured': start != AppStage.setup});
    developer = true;
    stage = start;
    projects = [];
    conversations = backend.summaries.map(ConversationSummary.fromJson).toList();
  }
  final DemoBackend backend;

  void _move(AppStage next) {
    config = config!.withToken(next == AppStage.ready ? 'demo' : null);
    stage = next;
    notifyListeners();
  }

  @override
  Future<void> boot() async {}
  @override
  Future<void> open(CoreConfig c, {ServerStatus? verified}) async => _move(AppStage.login);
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
    backend.client.close();
    device.link.dispose();
    super.dispose();
  }
}

typedef _Json = Map<String, dynamic>;

class DemoBackend implements LocalBackend {
  DemoBackend(this.scenario);
  final String scenario;
  @override
  late final http.Client client = MockClient(_handle);
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => _DemoChat(config, onReceive, this);

  static const preset = {'id': 'demo', 'name': 'Unum Demo', 'base_url': demoOrigin};
  final status = <String, dynamic>{
    'name': 'Unum Demo',
    'version': '1.0.0',
    'configured': true,
    'auth': {'mode': 'password'},
    'llm_defaults': {
      'model': 'demo',
      'has_key': true,
      'base_url': demoOrigin,
      'presets': [preset],
    },
  };
  Map<String, dynamic> summary(String id, String title) => {
    'id': id,
    'title': title,
    'created_at': 1750000000,
    'updated_at': 1750000000,
  };
  late final summaries = [summary('demo', 'Release review')];
  int nextId = 0;
  late final history = <String, List<TranscriptItem>>{
    'demo': [
      if (scenario == 'chat.long')
        for (var i = 1; i <= 50; i++) ...[
          UserItem('Review #$i'),
          AssistantItem('**#$i** · ${'Report ' * 30}'),
        ],
      const UserItem('Review the release checklist.'),
      if (scenario == 'chat.approval')
        const RequestItem(
          'review',
          ApprovalRequest(
            tool: 'read',
            arguments: {'path': 'README.md'},
            summary: 'Read README.md',
            rememberChat: true,
          ),
          RequestPending(),
        )
      else if (scenario == 'chat.error')
        const ErrorItem('429 · Too many requests')
      else if (scenario == 'chat.streaming')
        const AssistantItem('Checking **release notes**…')
      else
        const AssistantItem(
          '## Release checklist\n\n- **Build** complete\n- Review translations\n\n| Platform | Status |\n| --- | --- |\n| Web | Ready |\n| Mobile | Pending |\n\n```dart\nvoid main() => runApp(const App());\n```',
        ),
    ],
  };
  late bool running = scenario == 'chat.streaming' || scenario == 'chat.approval';
  late final envs = <_Json>[
    for (
      var i = 1;
      i <=
          (scenario == 'env.empty'
              ? 0
              : scenario == 'env.many'
              ? 100
              : 3);
      i++
    )
      {
        'name': 'sandbox-$i',
        'provider': 'node',
        'state': i.isOdd && scenario != 'env.offline' ? 'connected' : 'disconnected',
        'enabled': i != 3,
        'hostname': 'studio-$i',
        'os': 'linux',
        'home': '/workspace',
        'display_name': scenario == 'env.many' ? 'Workspace $i ${'Release candidate ' * 6}' : 'Studio $i',
      },
  ];
  late final resources = <String, Object>{
    '/api/status': status,
    '/api/envs': envs,
    '/api/projects': [],
    '/api/conversations': summaries,
    '/api/settings/providers': {
      'default_id': 'demo',
      'presets': [preset],
      'providers': [
        {...preset, 'preset': 'demo', 'model': 'demo', 'key_source': 'server', 'header_names': []},
      ],
    },
    '/api/settings/features': <String, dynamic>{
      'notes': 'read_write',
      'subagents': {'enabled': true, 'max_concurrent': 3, 'max_steps': 10, 'max_runs_per_turn': 5},
    },
    '/api/diagnostics/prompt': {'text': '# Unum Demo'},
    '/api/schedules/unread': 0,
    '/api/settings/instructions': const CustomInstructions().toJson(),
    '/api/settings/policy': ToolPolicy(rules: {}, mode: 'auto').toJson(),
    '/api/settings/skills': {'access': 'read_write'},
    '/api/settings/mcp': {'access': 'manage'},
    '/api/schedules': {
      'settings': {'enabled': true, 'access': 'manage'},
      'tasks': [],
    },
    '/api/sessions': [
      {'id': 'demo', 'name': 'Studio', 'current': true, 'created_at': 1750000000, 'last_seen': 1750000000},
    ],
    for (final name in ['files', 'vault/secrets', 'skills', 'mcp', 'capsules']) '/api/$name': [],
  };

  Future<http.Response> _handle(http.Request request) async {
    final path = request.url.path;
    final method = request.method;
    http.Response reply(Object data, [int code = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      code,
      request: request,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
    if (method == 'GET' && resources.containsKey(path)) {
      if (path == '/api/envs') {
        if (scenario == 'env.loading') return Completer<http.Response>().future;
        if (scenario == 'env.error') return reply({'error': 'Demo · HTTP 503'}, 503);
      }
      return reply(resources[path]!);
    }
    _Json body() => jsonDecode(request.body) as _Json;
    if (method == 'POST') {
      switch (path) {
        case '/api/auth/login':
        case '/api/setup':
          return reply({'token': 'demo'});
        case '/api/setup/check':
          return reply({});
        case '/api/llm/models':
          return reply(['demo']);
        case '/api/notes/search':
          return reply({'results': [], 'has_more': false});
        case '/api/envs':
          final env = {...body(), 'state': 'disconnected'};
          if (envs.any((e) => e['name'] == env['name'])) return reply({'error': 'Demo · HTTP 409'}, 409);
          envs.add(env);
          return reply({'env': env, 'pairing_token': 'DEMO'});
      }
    }
    if (method == 'PUT' &&
        const {
          '/api/settings/instructions',
          '/api/settings/skills',
          '/api/settings/mcp',
          '/api/settings/policy',
        }.contains(path)) {
      return reply(resources[path] = body());
    }
    if (method == 'PATCH' && path == '/api/settings/features') {
      final features = resources[path] as _Json;
      final update = body();
      if (update['subagents'] case final Map changes) {
        update['subagents'] = {...features['subagents'] as _Json, ...changes};
      }
      return reply(features..addAll(update));
    }
    if (path.startsWith('/api/envs/')) {
      final env = envs.where((e) => e['name'] == request.url.pathSegments[2]).firstOrNull;
      if (env != null) {
        if (method == 'PUT') return reply(env..addAll(body()));
        if (method == 'DELETE') return reply(envs.remove(env));
      }
    }
    if (method == 'DELETE' && path.startsWith('/api/conversations/')) {
      final id = request.url.pathSegments.last;
      summaries.removeWhere((s) => s['id'] == id);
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
  @override
  Stream<CoreEvent> get events => _stream.stream;
  @override
  Future<void> connect() async {}
  @override
  void ping() => onReceive?.call();
  @override
  void open(String? id, {String? project}) {
    this.id = id;
    _stream.add(Opened(id, List.of(store.history[id] ?? []), running: id == 'demo' && store.running));
  }

  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) {
    if (id == null) {
      id = 'demo-${++store.nextId}';
      final summary = store.summary(id!, text);
      store.summaries.insert(0, summary);
      _stream.add(Created(ConversationSummary.fromJson(summary)));
    }
    final answer = '**Demo** · $text';
    (store.history[id!] ??= []).addAll([UserItem(text), AssistantItem(answer)]);
    _stream
      ..add(const AssistantStart())
      ..add(AssistantDelta(answer))
      ..add(const TurnDone());
  }

  void _resolve(RequestState state) {
    final items = store.history[id]!;
    final index = items.indexWhere((item) => item is RequestItem && item.state is RequestPending);
    if (index >= 0) {
      final item = items[index] as RequestItem;
      items[index] = RequestItem(item.id, item.request, state);
      _stream.add(RequestUpdated(item.id, state));
    }
    store.running = false;
    _stream.add(TurnDone(stopped: state is RequestCancelled));
  }

  @override
  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) =>
      _resolve(const RequestApproved());
  @override
  void deny(String request) => _resolve(const RequestDenied());
  @override
  void stop() => _resolve(const RequestCancelled());
  @override
  void execute(ChatCommand command, String instructions, ModelSelection? selection) =>
      _stream.add(CommandResult('Demo · ${command.name}'));
  @override
  Future<void> close() => _stream.close();
}
