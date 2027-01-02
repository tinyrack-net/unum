part of '../core_client.dart';

/// A completely local backend must supply both transports together.
abstract interface class LocalBackend {
  http.Client get client;
  ChatConnection chat(CoreConfig config, void Function()? onReceive);
}

/// A server address plus, once signed in, a session token.
class CoreConfig {
  const CoreConfig({required this.baseUrl, this.token, this.backend, this.chatObserver})
    : connectClient = null;

  /// In-memory only. The authenticated transport owner supplies and closes the
  /// client. This reserved origin is only a request key, never a dial target.
  static final connectOrigin = Uri.parse('https://connect.invalid');
  CoreConfig.connect(ConnectReadClient client, {this.chatObserver})
    : connectClient = client,
      baseUrl = connectOrigin.origin,
      token = null,
      backend = null;

  final ConnectReadClient? connectClient;
  final ChatObserver? chatObserver;
  final LocalBackend? backend;

  /// e.g. `http://127.0.0.1:7000`
  final String baseUrl;
  final String? token;

  CoreConfig withToken(String? token) {
    if (connectClient != null) throw StateError('Connect does not use direct sessions');
    return CoreConfig(baseUrl: baseUrl, token: token, backend: backend);
  }

  Uri http(String path) {
    if (connectClient == null) return Uri.parse('${normalize(baseUrl)}$path');
    // Reject traversal before Uri can normalize an unsupported route into a
    // permitted one. Query values are added separately via Uri.replace.
    final uri = Uri.parse('$connectOrigin$path');
    if (!path.startsWith('/api/') || uri.path != path || uri.hasQuery || uri.hasFragment) {
      throw StateError('Invalid Connect path');
    }
    return uri;
  }

  Uri ws(String path) {
    if (connectClient != null) throw StateError('Connect cannot open direct sockets');
    if (backend != null) throw StateError('Local sessions cannot open sockets');
    final base = Uri.parse(normalize(baseUrl));
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}$path',
      queryParameters: {'token': ?token},
    );
  }

  Uri activityStream() {
    final uri = ws('/api/events');
    return uri.replace(queryParameters: {...uri.queryParameters, 'sparse': 'true'});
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
  const ApiException(this.status, this.message, {this.expired = false, this.code});
  final bool expired;

  /// Stable reason from the server. A coded failure concerns the request (for
  /// example a model provider refusing a key), never this session or server.
  final String? code;
  bool get connectionFailure =>
      code == null && (status == 0 || status == 408 || status >= 500 || unauthorized);
  final int status;
  final String message;

  bool get unauthorized => status == 401 && code == null;

  @override
  String toString() => message;
}
