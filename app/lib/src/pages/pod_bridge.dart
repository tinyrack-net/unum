import 'dart:async';
import 'dart:convert';

import '../core_client.dart';
import '../queries.dart';
import 'capsule_refresh.dart';

/// Authorizes one mounted view's requests. Both platforms share the rules;
/// only the transport to the isolated page differs.
class PodBridge {
  PodBridge({required this.queries, required this.pod, required this.refresh})
    : assert(refresh == null || (refresh.id == pod.id && refresh.revision == pod.revision));
  final SessionQueries queries;
  final PodSummary pod;
  final CapsuleRefresh? refresh;

  /// The data version the page last read. Writes must match it exactly.
  int generation = 0;

  /// False only for a definite answer. A view cannot reach anything while the
  /// server is away, so losing the connection keeps the data on screen.
  Future<bool> allowed() async {
    try {
      return await queries.checkPodBrowserAccess(pod);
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
      await queries.api.podBrowserStream(
        pod.id,
        stream: id,
        revision: pod.revision,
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
        final result = await queries.api.podBrowserStream(
          pod.id,
          stream: cursor.id,
          revision: pod.revision,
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
          pod.internet &&
          (path.startsWith('https://') || path.startsWith('http://')) &&
          method == 'GET' &&
          body == null &&
          type == null;
      if (external || path.startsWith('/api/')) {
        return _send(seq, PodRequest(method: method, path: path, body: body, contentType: type), external);
      }
    }
    throw const FormatException('Invalid capsule request');
  }

  Future<List<Object?>> _send(int seq, PodRequest request, bool external) async {
    final latest = refresh?.status?.generation ?? 0;
    final PodHttpOutput result;
    try {
      result = await queries.api.podHttp(
        pod.id,
        revision: pod.revision,
        // A local read adopts whatever is current. A public resource only has
        // to name the current version; it says nothing about what was read.
        generation: external
            ? (latest > generation ? latest : generation)
            : request.method == 'GET'
            ? null
            : generation,
        browser: true,
        request: request,
      );
    } on ApiException catch (e) {
      // Never repeat a write. The page reads again and decides.
      if (e.expired || const {401, 403, 404, 410}.contains(e.status)) rethrow;
      if (e.status == 409) {
        if (!await allowed()) rethrow;
        return _failure(409, 'Capsule data changed');
      }
      if (e.connectionFailure && !e.unauthorized) return _failure(503, 'Server unavailable');
      return _failure(e.status, 'Capsule request failed');
    }
    if (result.revision != pod.revision) throw StateError('Stale capsule');
    if (!external) generation = result.generation;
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
