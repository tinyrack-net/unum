import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

/// Connection settings for agent-core.
class CoreConfig {
  const CoreConfig({required this.baseUrl, required this.token});

  /// e.g. `http://127.0.0.1:7000`
  final String baseUrl;
  final String token;

  Uri http(String path) => Uri.parse('${_trim(baseUrl)}$path');

  Uri ws(String path) {
    final base = Uri.parse(_trim(baseUrl));
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: path,
      queryParameters: {'token': token},
    );
  }

  static String _trim(String s) =>
      s.endsWith('/') ? s.substring(0, s.length - 1) : s;
}

/// Events streamed by core during a turn. Mirrors `proto::client::CoreToClient`.
sealed class CoreEvent {
  const CoreEvent();

  static CoreEvent fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'assistant_message' => AssistantMessage(j['text'] as String),
    'tool_call' => ToolCallEvent(
      j['id'] as String,
      j['name'] as String,
      j['arguments'],
    ),
    'tool_result' => ToolResultEvent(
      j['id'] as String,
      j['ok'] as bool,
      j['output'] as String,
    ),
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

/// One chat session over WebSocket.
class ChatConnection {
  ChatConnection(this.config);

  final CoreConfig config;
  WebSocketChannel? _channel;
  final _events = StreamController<CoreEvent>.broadcast();

  Stream<CoreEvent> get events => _events.stream;

  Future<void> connect() async {
    final channel = WebSocketChannel.connect(config.ws('/ws'));
    await channel.ready;
    _channel = channel;
    channel.stream.listen(
      (data) => _events.add(
        CoreEvent.fromJson(jsonDecode(data as String) as Map<String, dynamic>),
      ),
      onError: (Object e) => _events.add(CoreError('connection error: $e')),
      onDone: () => _events.add(const CoreError('disconnected from core')),
    );
  }

  void send(String text) =>
      _channel?.sink.add(jsonEncode({'type': 'user_message', 'text': text}));

  void reset() => _channel?.sink.add(jsonEncode({'type': 'reset'}));

  Future<void> close() async {
    await _channel?.sink.close();
    await _events.close();
  }
}

/// Environment summary. Mirrors `proto::hub::EnvInfo`.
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

/// REST calls for environment management.
class EnvApi {
  EnvApi(this.config, {http.Client? client}) : _http = client ?? http.Client();

  final CoreConfig config;
  final http.Client _http;

  Map<String, String> get _headers => {
    'authorization': 'Bearer ${config.token}',
    'content-type': 'application/json',
  };

  Future<List<EnvInfo>> list() async {
    final body = await _send(
      _http.get(config.http('/api/envs'), headers: _headers),
    );
    return (body as List)
        .map((e) => EnvInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<List<String>> runtimes() async {
    final body = await _send(
      _http.get(config.http('/api/runtimes'), headers: _headers),
    );
    return (body as List).cast<String>();
  }

  Future<CreatedEnv> create({
    required String name,
    required String provider,
    String? runtime,
  }) async {
    final body = await _send(
      _http.post(
        config.http('/api/envs'),
        headers: _headers,
        body: jsonEncode({
          'name': name,
          'provider': provider,
          'runtime': ?runtime,
        }),
      ),
    ) as Map<String, dynamic>;
    return CreatedEnv(
      EnvInfo.fromJson(body['env'] as Map<String, dynamic>),
      body['pairing_token'] as String?,
    );
  }

  Future<void> delete(String name) =>
      _send(_http.delete(config.http('/api/envs/$name'), headers: _headers));

  Future<String> repair(String name, String level) async {
    final body = await _send(
      _http.post(
        config.http('/api/envs/$name/repair'),
        headers: _headers,
        body: jsonEncode({'level': level}),
      ),
    ) as Map<String, dynamic>;
    return body['summary'] as String;
  }

  Future<Object?> _send(Future<http.Response> request) async {
    final resp = await request;
    if (resp.statusCode >= 400) {
      String message;
      try {
        message =
            (jsonDecode(resp.body) as Map<String, dynamic>)['error'] as String;
      } catch (_) {
        message = 'HTTP ${resp.statusCode}';
      }
      throw Exception(message);
    }
    if (resp.body.isEmpty) return null;
    return jsonDecode(resp.body);
  }
}
