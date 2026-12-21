import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';

void main() {
  test('search encodes the query and decodes grouped results', () async {
    const query = '개발 & C++ #1';
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.url.path, '/api/search');
      expect(request.url.queryParameters, {'q': query, 'scope': 'all', 'offset': '0'});
      expect(request.headers['authorization'], 'Bearer demo');
      return http.Response(
        jsonEncode({
          'items': [
            {
              'kind': 'chat',
              'id': 'a',
              'title': 'A',
              'detail': 'Workspace',
              'snippet': 'test',
              'project': 'p',
              'index': 0,
              'count': 2,
            },
            {'kind': 'capsule', 'id': 'b', 'title': 'B'},
          ],
          'more': ['chat'],
        }),
        200,
      );
    });
    final api = CoreApi(
      const CoreConfig(baseUrl: demoOrigin, token: 'demo'),
      client: client,
    );
    final page = await api.search(query);
    expect(page.more, ['chat']);
    final hit = page.items.first;
    expect(
      [hit.kind, hit.id, hit.title, hit.detail, hit.snippet, hit.project, hit.index, hit.count],
      ['chat', 'a', 'A', 'Workspace', 'test', 'p', 0, 2],
    );
    final other = page.items.last;
    expect([other.detail, other.snippet, other.project, other.index, other.count], ['', '', null, null, 0]);
  });

  CoreApi demo(String scene) => CoreApi(CoreConfig(baseUrl: demoOrigin, backend: DemoBackend(scene, {})));

  test('activity search matches titles, message bodies and scoped pages', () async {
    final api = demo('chat.activity');
    final result = await api.search('REVIEW');
    expect(result.items.map((hit) => hit.kind).toSet(), {'chat', 'note', 'file', 'skill', 'schedule'});
    expect(result.more, containsAll(['chat', 'note']));
    final build = result.items.singleWhere((hit) => hit.id == 'build');
    expect(build.project, 'workspace');
    expect(build.snippet, 'Review build.');
    expect(build.index, 0);
    expect(build.count, 1);
    final title = (await api.search('Weekly')).items.single;
    expect(title.id, 'report');
    expect(title.index, isNull);
    final next = await api.search('review', scope: 'note', offset: 3);
    expect(next.items.single.title, 'Release notes 4');
    expect(next.more, isEmpty);
    expect((await api.search('studio')).items.map((hit) => hit.kind).toSet(), {'env', 'mcp'});
    expect((await api.search('workspace')).items.single.kind, 'project');
    expect((await api.search('dashboard 1')).items.single.kind, 'capsule');
  });

  test('history matches use absolute transcript indices', () async {
    final api = demo('chat.history');
    final old = (await api.search('build #33')).items.single;
    expect(old.index, 65);
    expect(old.count, 2);
    expect((await api.search('checklist', scope: 'chat')).items.single.index, 100);
  });
}
