import 'dart:async';
import 'dart:convert';

import '../core_client.dart';
import '../queries.dart';
import 'capsule_refresh.dart';

/// Authorizes one mounted view's requests. Both platforms share the rules;
/// only the transport to the isolated page differs.
class CapsuleBridge {
  CapsuleBridge({required this.queries, required this.card, required this.refresh})
    : assert(refresh == null || (refresh.id == card.id && refresh.revision == card.revision));
  final SessionQueries queries;
  final CapsuleSummary card;
  final CapsuleRefresh? refresh;

  /// False only for a definite answer. A view cannot reach anything while the
  /// server is away, so losing the connection keeps the data on screen.
  Future<bool> allowed() async {
    try {
      return await queries.checkCapsuleBrowserAccess(card);
    } on ApiException catch (e) {
      return e.connectionFailure && !e.unauthorized;
    } on TimeoutException {
      return true;
    }
  }

  static List<Object?> _failure(int status, String message) => [
    status,
    'application/json',
    jsonEncode({'error': message}),
  ];

  // Only this mounted bridge knows the server handles. Remove a cursor while
  // awaiting its response: neither overlapping nor failed pulls can replay it.
  final _streams = <int, ({String id, int part})>{};
  bool _closed = false;

  void shutdown() {
    _closed = true;
    for (final cursor in _streams.values) {
      unawaited(_cancel(cursor.id, cursor.part));
    }
    _streams.clear();
  }

  Future<void> _cancel(String id, int part) async {
    try {
      await queries.api.capsuleBrowserStream(
        card.id,
        stream: id,
        revision: card.revision,
        part: part,
        cancel: true,
      );
    } catch (_) {
      // Best effort on teardown. Never retry an uncertain operation.
    }
  }

  void _track(int seq, String id, int part) {
    if (_closed) {
      unawaited(_cancel(id, part));
      throw StateError('Closed capsule');
    }
    _streams[seq] = (id: id, part: part);
  }

  /// Returns [status, type, body] with an optional streaming flag, or [done, chunk].
  Future<List<Object?>> request(Object? packet) async {
    if (_closed) throw StateError('Closed capsule');
    if (packet case [int seq, String op, int part] when op == 'pull' || op == 'cancel') {
      final cursor = _streams[seq];
      if (cursor == null || cursor.part != part) throw const FormatException('Invalid capsule stream part');
      _streams.remove(seq);
      try {
        final result = await queries.api.capsuleBrowserStream(
          card.id,
          stream: cursor.id,
          revision: card.revision,
          part: part,
          cancel: op == 'cancel',
        );
        if (!result.done && op == 'pull') _track(seq, cursor.id, part + 1);
        return [result.done, result.chunk];
      } on ApiException catch (e) {
        // Reject only the reader on transport loss or an interrupted upstream.
        // Revocation (including 409) must still stop the entire view.
        if (e.status == 502 || (e.connectionFailure && !e.unauthorized)) return [false, ''];
        rethrow;
      }
    }
    if (packet case [int seq, final String method, final String path, final String? body, final String? type]
        when !_streams.containsKey(seq) && const {'GET', 'POST'}.contains(method) && path.length <= 2048) {
      if (path == '/api/__unum/sign-in') {
        final valid =
            method == 'POST' &&
            type == 'application/json' &&
            body != null &&
            RegExp(r'^\s*\{\s*\}\s*$').hasMatch(body);
        final result = valid ? await refresh?.signInFromPage() : null;
        return [
          200,
          'application/json',
          jsonEncode(result ?? {'ok': false, 'error': valid ? 'unavailable' : 'invalid_arguments'}),
        ];
      }
      final external =
          card.internet &&
          (path.startsWith('https://') || path.startsWith('http://')) &&
          method == 'GET' &&
          body == null &&
          type == null;
      if (external || path.startsWith('/api/')) {
        return _send(seq, CapsuleRequest(method: method, path: path, body: body, contentType: type));
      }
    }
    throw const FormatException('Invalid capsule request');
  }

  Future<List<Object?>> _send(int seq, CapsuleRequest request) async {
    final CapsuleHttpOutput result;
    try {
      result = await queries.api.capsuleHttp(
        card.id,
        revision: card.revision,
        browser: true,
        request: request,
      );
    } on ApiException catch (e) {
      // Never repeat a write. The page reads again and decides.
      if (e.expired || const {401, 403, 404, 409, 410}.contains(e.status)) rethrow;
      if (e.connectionFailure && !e.unauthorized) return _failure(503, 'Server unavailable');
      return _failure(e.status, 'Capsule request failed');
    }
    final r = result.response;
    if (result.stream case final id?) {
      _track(seq, id, 0);
      return [r.status, r.contentType, '', true];
    }
    return [r.status, r.contentType, r.body];
  }

  /// Everything the page may know about a run. No run ID, address or profile.
  static String pageJson(RefreshStatus status) => jsonEncode({
    'state': status.state.wire,
    'finishedAt': status.finishedAt,
    'message': status.message,
    if (status case PageRefreshStatus(error: final error?)) 'error': error,
    if (status case PageRefreshStatus(signIn: final signIn?)) 'signIn': signIn,
  });

  Future<String> requestRefresh() async =>
      pageJson(await refresh?.forceFromPage() ?? const RefreshStatus(RefreshState.idle));
}
