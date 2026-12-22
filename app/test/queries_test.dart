import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/queries.dart';

class _Api implements CoreApi {
  final libraries = <Completer<List<PodSummary>>>[];
  @override
  Future<List<PodSummary>> capsuleLibrary() {
    final c = Completer<List<PodSummary>>();
    libraries.add(c);
    return c.future;
  }

  final requests = <Completer<FileTimeline>>[];
  @override
  Future<FileTimeline> fileTimeline() {
    final c = Completer<FileTimeline>();
    requests.add(c);
    return c.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  test('browser access rechecks consent independently of a pending library read', () async {
    const pod = PodSummary('a', 'A', 1, browser: true, hasBrowser: true, hasView: true);
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final pending = q.fetch(Queries.capsuleLibrary);
    final check = q.checkPodBrowserAccess(pod);
    expect(api.libraries, hasLength(2));
    api.libraries.last.complete(const [
      PodSummary('a', 'A', 1, hasBrowser: true, hasView: true),
      PodSummary('a', 'A', 2, browser: true, hasBrowser: true, hasView: true),
      PodSummary('b', 'B', 1, browser: true, hasBrowser: true, hasView: true),
    ]);
    expect(await check, isFalse);
    api.libraries.first.complete(const [pod]);
    await pending;
    expect(q.peek(Queries.capsuleLibrary)!.first.canRunBrowser, isFalse);
    final allowed = q.checkPodBrowserAccess(pod);
    api.libraries.last.complete(const [pod]);
    expect(await allowed, isTrue);
  });
  const old = FileTimeline(0, 1, 42, []), fresh = FileTimeline(0, 0, 0, []);
  test('watermark reads finish independently of local cache invalidation', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final key = Queries.fileTimeline;
    final initial = q.fetch(key);
    api.requests.first.complete(old);
    await initial;
    final sync = q.fresh(key);
    final request = api.requests.last;
    q.invalidate([key]);
    request.complete(fresh);
    expect(await sync, fresh);
  });
  test('overlapping notifications do not strand an in-flight page read', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final first = q.fetch(Queries.fileTimeline);
    q.changed('files');
    api.requests.first.complete(old);
    expect(await first.timeout(const Duration(seconds: 2)), old);
    expect(q.peek(Queries.fileTimeline), isNull);
    final next = q.fetch(Queries.fileTimeline);
    api.requests.last.complete(fresh);
    expect(await next, fresh);
  });
  test('cold reads coalesce, revalidation retains the old frame, logout isolates data', () async {
    final api = _Api();
    final q = SessionQueries(api);
    final key = Queries.fileTimeline;
    expect(q.peek(key), isNull);
    expect(api.requests, isEmpty);
    final first = q.fetch(key), second = q.fetch(key);
    expect(api.requests, hasLength(1));
    api.requests.single.complete(old);
    expect(await first, old);
    expect(await second, old);
    final refresh = q.fetch(key);
    expect(q.peek(key), old);
    final same = q.fetch(key);
    expect(api.requests, hasLength(2));
    api.requests.last.complete(fresh);
    expect(await refresh, fresh);
    expect(await same, fresh);
    expect(q.peek(key), fresh);
    q.dispose();
    expect(q.peek(key), isNull);
    final next = SessionQueries(api);
    expect(next.peek(key), isNull);
    next.dispose();
  });
  test('note search completes without invalidating itself, but saving invalidates notes', () async {
    final mutations = <String>[];
    late final SessionQueries q;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        final search = request.url.path == '/api/notes/search';
        return http.Response(search ? '{"results":[],"has_more":false}' : '{}', 200, request: request);
      }),
      onMutation: (uri) {
        mutations.add(uri.path);
        q.mutation(uri);
      },
    );
    q = SessionQueries(api);
    addTearDown(q.dispose);
    final result = await q.fetch(Queries.notes).timeout(const Duration(seconds: 2));
    expect(result.$1, isEmpty);
    expect(q.peek(Queries.notes), result);
    expect(mutations, isEmpty);
    await api.saveNote(null, null, 'Title', 'Content');
    expect(mutations, ['/api/notes']);
  });

  test('idle invalidation bypasses freshness and superseded responses cannot roll back a snapshot', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final key = Queries.fileTimeline;
    final initial = q.fetch(key);
    api.requests.single.complete(old);
    await initial;
    expect(await q.fetch(key, staleTime: const Duration(minutes: 1)), old);
    expect(api.requests, hasLength(1));
    final slow = q.fetch(key);
    q.changed('files');
    expect(q.peek(key), old);
    final next = q.fetch(key, staleTime: const Duration(minutes: 1));
    expect(api.requests, hasLength(3));
    api.requests.last.complete(fresh);
    await next;
    api.requests[1].complete(old);
    await slow;
    expect(q.peek(key), fresh);
  });

  test('failed refresh keeps a snapshot only while access remains valid', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final key = Queries.fileTimeline;
    final initial = q.fresh(key);
    api.requests.single.complete(old);
    await initial;
    for (final code in [503, 403]) {
      final pending = q.fetch(key);
      api.requests.last.completeError(ApiException(code, 'test'));
      await expectLater(pending, throwsA(isA<ApiException>()));
      expect(q.peek(key), code == 503 ? old : null);
    }
  });

  test('detail keys have a bounded least-recently-used window', () async {
    final q = SessionQueries(_Api());
    addTearDown(q.dispose);
    Query<int> key(int i) => q.key(('notes', i), (_) async => i);
    for (var i = 0; i < 64; i++) {
      await q.fetch(key(i));
    }
    expect(q.peek(key(0)), 0);
    await q.fetch(key(64));
    expect(q.peek(key(0)), 0);
    expect(q.peek(key(1)), isNull);
  });

  test('mutation invalidates matching keys, not unrelated reads', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final first = q.fetch(Queries.fileTimeline);
    api.requests.single.complete(old);
    await first;
    q.mutation(Uri.parse('https://example.test/api/capsules/a'));
    expect(q.peek(Queries.fileTimeline), old);
    q.mutation(Uri.parse('https://example.test/api/files/a'));
    final reload = q.fetch(Queries.fileTimeline);
    expect(api.requests, hasLength(2));
    api.requests.last.complete(fresh);
    expect(await reload, fresh);
  });
}
