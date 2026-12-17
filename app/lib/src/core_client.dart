import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

/// A server address plus, once signed in, a session token.
class CoreConfig {
  const CoreConfig({required this.baseUrl, this.token});

  /// e.g. `http://127.0.0.1:7000`
  final String baseUrl;
  final String? token;

  CoreConfig withToken(String? token) => CoreConfig(baseUrl: baseUrl, token: token);

  Uri http(String path) => Uri.parse('${normalize(baseUrl)}$path');

  Uri ws(String path) {
    final base = Uri.parse(normalize(baseUrl));
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}$path',
      queryParameters: {'token': ?token},
    );
  }

  /// Adds a scheme when missing and strips trailing slashes.
  static String normalize(String url) {
    var s = url.trim();
    if (!s.contains('://')) s = 'http://$s';
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }
}

class ApiException implements Exception {
  const ApiException(this.status, this.message);
  final int status;
  final String message;

  bool get unauthorized => status == 401;

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Models (mirror crates/proto/src/client.rs and hub.rs)

class LlmDefaults {
  LlmDefaults.fromJson(Map<String, dynamic> j)
    : baseUrl = j['base_url'] as String,
      model = j['model'] as String,
      hasKey = j['has_key'] as bool;

  final String baseUrl;
  final String model;
  final bool hasKey;
}

class ServerStatus {
  ServerStatus.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      version = j['version'] as String,
      configured = j['configured'] as bool,
      llmDefaults = LlmDefaults.fromJson(j['llm_defaults'] as Map<String, dynamic>);

  final String name;
  final String version;
  final bool configured;
  final LlmDefaults llmDefaults;
}

class LlmSettings {
  LlmSettings.fromJson(Map<String, dynamic> j)
    : baseUrl = j['base_url'] as String,
      model = j['model'] as String,
      keySource = j['key_source'] as String;

  final String baseUrl;
  final String model;

  /// `custom`, `server` or `none`.
  final String keySource;
}

class SessionInfo {
  SessionInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      createdAt = DateTime.fromMillisecondsSinceEpoch((j['created_at'] as int) * 1000),
      lastSeen = DateTime.fromMillisecondsSinceEpoch((j['last_seen'] as int) * 1000),
      current = j['current'] as bool;

  final String id;
  final String name;
  final DateTime createdAt;
  final DateTime lastSeen;
  final bool current;
}

class EnvInfo {
  EnvInfo.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      provider = j['provider'] as String,
      runtime = j['runtime'] as String?,
      state = j['state'] as String,
      mode = j['mode'] as String,
      capabilities = (j['capabilities'] as List).cast<String>(),
      roots = (j['roots'] as List).cast<String>(),
      snapshots = (j['snapshots'] as List).cast<String>(),
      hostname = j['hostname'] as String?;

  final String name;
  final String provider;
  final String? runtime;
  final String state;
  final String mode;
  final List<String> capabilities;
  final List<String> roots;
  final List<String> snapshots;
  final String? hostname;
}

class CreatedEnv {
  const CreatedEnv(this.env, this.pairingToken);
  final EnvInfo env;
  final String? pairingToken;
}

// ---------------------------------------------------------------------------
// REST client

class CoreApi {
  CoreApi(this.config, {http.Client? client}) : _http = client ?? http.Client();

  final CoreConfig config;
  final http.Client _http;

  Map<String, String> get _headers => {
    'content-type': 'application/json',
    if (config.token != null) 'authorization': 'Bearer ${config.token}',
  };

  // Setup and auth -----------------------------------------------------------

  Future<ServerStatus> status() async =>
      ServerStatus.fromJson(await _json(_http.get(config.http('/api/status'))) as Map<String, dynamic>);

  Future<List<String>> models({required String baseUrl, String? apiKey, String? setupCode}) async {
    final body = await _json(
      _http.post(
        config.http('/api/llm/models'),
        headers: _headers,
        body: jsonEncode({'base_url': baseUrl, 'api_key': ?apiKey, 'setup_code': ?setupCode}),
      ),
    );
    return (body as List).cast<String>();
  }

  /// Returns the session token.
  Future<String> setup({
    required String setupCode,
    required String password,
    required String baseUrl,
    String? apiKey,
    required String model,
    required String deviceName,
    required bool createSandbox,
  }) async {
    final body = await _json(
      _http.post(
        config.http('/api/setup'),
        headers: _headers,
        body: jsonEncode({
          'setup_code': setupCode,
          'password': password,
          'llm': {'base_url': baseUrl, 'api_key': ?apiKey, 'model': model},
          'device_name': deviceName,
          'create_sandbox': createSandbox,
        }),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  /// Returns the session token.
  Future<String> login({required String password, required String deviceName}) async {
    final body = await _json(
      _http.post(
        config.http('/api/auth/login'),
        headers: _headers,
        body: jsonEncode({'password': password, 'device_name': deviceName}),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  Future<void> logout() => _json(_http.post(config.http('/api/auth/logout'), headers: _headers));

  Future<void> changePassword(String current, String next) => _json(
    _http.post(
      config.http('/api/auth/password'),
      headers: _headers,
      body: jsonEncode({'current_password': current, 'new_password': next}),
    ),
  );

  Future<List<SessionInfo>> sessions() async {
    final body = await _json(_http.get(config.http('/api/sessions'), headers: _headers));
    return (body as List).map((e) => SessionInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> revokeSession(String id) =>
      _json(_http.delete(config.http('/api/sessions/$id'), headers: _headers));

  // Settings -------------------------------------------------------------------

  Future<LlmSettings> llmSettings() async => LlmSettings.fromJson(
    await _json(_http.get(config.http('/api/settings/llm'), headers: _headers)) as Map<String, dynamic>,
  );

  Future<LlmSettings> saveLlmSettings({
    required String baseUrl,
    String? apiKey,
    required String model,
  }) async => LlmSettings.fromJson(
    await _json(
      _http.put(
        config.http('/api/settings/llm'),
        headers: _headers,
        body: jsonEncode({'base_url': baseUrl, 'api_key': ?apiKey, 'model': model}),
      ),
    ) as Map<String, dynamic>,
  );

  // Environments ---------------------------------------------------------------

  Future<List<EnvInfo>> envs() async {
    final body = await _json(_http.get(config.http('/api/envs'), headers: _headers));
    return (body as List).map((e) => EnvInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<List<String>> runtimes() async {
    final body = await _json(_http.get(config.http('/api/runtimes'), headers: _headers));
    return (body as List).cast<String>();
  }

  Future<CreatedEnv> createEnv({required String name, required String provider, String? runtime}) async {
    final body = await _json(
      _http.post(
        config.http('/api/envs'),
        headers: _headers,
        body: jsonEncode({'name': name, 'provider': provider, 'runtime': ?runtime}),
      ),
    ) as Map<String, dynamic>;
    return CreatedEnv(
      EnvInfo.fromJson(body['env'] as Map<String, dynamic>),
      body['pairing_token'] as String?,
    );
  }

  Future<void> deleteEnv(String name) =>
      _json(_http.delete(config.http('/api/envs/$name'), headers: _headers));

  Future<String> repairEnv(String name, String level) async {
    final body = await _json(
      _http.post(
        config.http('/api/envs/$name/repair'),
        headers: _headers,
        body: jsonEncode({'level': level}),
      ),
    ) as Map<String, dynamic>;
    return body['summary'] as String;
  }

  Future<Object?> _json(Future<http.Response> request) async {
    final http.Response resp;
    try {
      resp = await request;
    } catch (e) {
      throw ApiException(0, 'Cannot reach the server ($e)');
    }
    if (resp.statusCode >= 400) {
      var message = 'HTTP ${resp.statusCode}';
      try {
        message = (jsonDecode(resp.body) as Map<String, dynamic>)['error'] as String;
      } catch (_) {}
      throw ApiException(resp.statusCode, message);
    }
    if (resp.body.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(resp.bodyBytes));
    } on FormatException {
      throw const ApiException(0, 'The server did not answer like an AGENT server');
    }
  }
}

// ---------------------------------------------------------------------------
// Chat

/// Events streamed by core during a turn. Mirrors `proto::client::CoreToClient`.
sealed class CoreEvent {
  const CoreEvent();

  static CoreEvent fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'assistant_message' => AssistantMessage(j['text'] as String),
    'tool_call' => ToolCallEvent(j['id'] as String, j['name'] as String, j['arguments']),
    'tool_result' => ToolResultEvent(j['id'] as String, j['ok'] as bool, j['output'] as String),
    'turn_done' => const TurnDone(),
    _ => CoreError(j['message'] as String? ?? 'unknown event ${j['type']}'),
  };
}

class AssistantMessage extends CoreEvent {
  const AssistantMessage(this.text);
  final String text;
}

class ToolCallEvent extends CoreEvent {
  const ToolCallEvent(this.id, this.name, this.arguments);
  final String id;
  final String name;
  final Object? arguments;
}

class ToolResultEvent extends CoreEvent {
  const ToolResultEvent(this.id, this.ok, this.output);
  final String id;
  final bool ok;
  final String output;
}

class TurnDone extends CoreEvent {
  const TurnDone();
}

class CoreError extends CoreEvent {
  const CoreError(this.message);
  final String message;
}

class ChatConnection {
  ChatConnection(this.config);

  /// Message of the [CoreError] emitted when the socket closes.
  static const disconnected = 'disconnected from the server';

  final CoreConfig config;
  WebSocketChannel? _channel;
  final _events = StreamController<CoreEvent>.broadcast();

  Stream<CoreEvent> get events => _events.stream;

  Future<void> connect() async {
    final channel = WebSocketChannel.connect(config.ws('/ws'));
    await channel.ready;
    _channel = channel;
    channel.stream.listen(
      (data) => _events.add(CoreEvent.fromJson(jsonDecode(data as String) as Map<String, dynamic>)),
      onError: (Object e) {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
      onDone: () {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
    );
  }

  void send(String text) => _channel?.sink.add(jsonEncode({'type': 'user_message', 'text': text}));

  void reset() => _channel?.sink.add(jsonEncode({'type': 'reset'}));

  Future<void> close() async {
    await _events.close();
    await _channel?.sink.close();
  }
}
