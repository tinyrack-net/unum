import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/queries.dart';

class _Api implements CoreApi {
  final requests = <Completer<List<String>>>[];
  @override
  Future<List<String>> sharedFiles() {
    final c = Completer<List<String>>();
    requests.add(c);
    return c.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  test('cold reads coalesce, revalidation retains the old frame, logout isolates data', () async {
    final api = _Api();
    final q = SessionQueries(api);
    final key = Queries.sharedFiles;
    expect(q.peek(key), isNull);
    expect(api.requests, isEmpty);
    final first = q.fetch(key), second = q.fetch(key);
    expect(api.requests, hasLength(1));
    api.requests.single.complete(['old']);
    expect(await first, ['old']);
    expect(await second, ['old']);
    final refresh = q.fetch(key);
    expect(q.peek(key), ['old']);
    final same = q.fetch(key);
    expect(api.requests, hasLength(2));
    api.requests.last.complete(['new']);
    expect(await refresh, ['new']);
    expect(await same, ['new']);
    expect(q.peek(key), ['new']);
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

  test('mutation invalidates matching keys, not unrelated reads', () async {
    final api = _Api();
    final q = SessionQueries(api);
    addTearDown(q.dispose);
    final first = q.fetch(Queries.sharedFiles);
    api.requests.single.complete(['a']);
    await first;
    q.mutation(Uri.parse('https://example.test/api/capsules/a'));
    expect(q.peek(Queries.sharedFiles), ['a']);
    q.mutation(Uri.parse('https://example.test/api/files/a'));
    final reload = q.fetch(Queries.sharedFiles);
    expect(api.requests, hasLength(2));
    api.requests.last.complete([]);
    expect(await reload, isEmpty);
  });
}
