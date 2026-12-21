import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/pods_page.dart';
import 'package:unum_app/src/session.dart';

class _Session implements AppSession {
  _Session(this.api);
  @override
  final CoreApi api;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(AppSession session, String id) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(
    body: PodsPage(session: session, id: id),
  ),
);

void main() {
  testWidgets('saved pod card opens the current pod and returns to the same chat', (t) async {
    final session = Scenario.find('chat.pod')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('en')),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    final link = find.text('Open pod · counter-0');
    expect(link, findsOneWidget);
    expect(find.byType(PodsPage), findsNothing);
    session.groupTools.value = false;
    await t.pumpAndSettle();
    expect(link, findsOneWidget);
    await t.tap(link);
    await t.pumpAndSettle();
    expect(find.text('Count: 3'), findsOneWidget);
    await t.tap(find.text('Add'));
    await t.pumpAndSettle();
    expect(find.text('Count: 4'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Back').last);
    await t.pumpAndSettle();
    expect(link, findsOneWidget);
  });
  testWidgets('only successful matching pod saves produce a shortcut', (t) async {
    final session = Scenario.find('chat.pod')!.create();
    addTearDown(session.dispose);
    const args = {'id': 'counter-0', 'revision': 0};
    const result = '{"id":"counter-0","title":"Counter","revision":1}';
    session.backend.history['demo'] = [
      const UserItem('Make a counter'),
      const ToolItem('1', 'pod_save', args, ok: false, output: result),
      const ToolItem('2', 'pod_preview', args, ok: true, output: result),
      const ToolItem('3', 'pod_save', args, ok: true, output: 'invalid'),
      const ToolItem('4', 'pod_save', {'id': 'different', 'revision': 0}, ok: true, output: result),
      const ToolItem('5', 'pod_save', {'id': 'counter-0', 'revision': 1}, ok: true, output: result),
      const AssistantItem('No change'),
    ];
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('en')),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('Open pod ·'), findsNothing);
  });
  test('browser bundle and requests use revision-bound owner endpoints', () async {
    const summary = {'id': 'a b', 'title': 'Shop', 'revision': 8};
    final legacy = PodSummary.fromJson(summary);
    expect(legacy.hasBrowser, isFalse);
    expect(legacy.browser, isFalse);
    final pod = PodSummary.fromJson({...summary, 'has_browser': true, 'browser': true});
    expect(pod.hasBrowser, isTrue);
    expect(pod.browser, isTrue);
    var revision = 8;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        expect(r.headers['authorization'], 'Bearer test');
        expect(r.url.path, '/api/pods/a%20b/browser');
        if (r.method == 'GET') {
          expect(r.url.query, 'revision=8');
          return http.Response(
            jsonEncode({
              'revision': revision,
              'generation': 3,
              'html': 'markup',
              'css': 'style',
              'js': 'script',
            }),
            200,
          );
        }
        expect(r.method, 'POST');
        expect(jsonDecode(r.body), {
          'revision': 8,
          'generation': 3,
          'request': {'method': 'GET', 'path': '/data'},
        });
        return http.Response(
          jsonEncode({
            'revision': 8,
            'generation': 3,
            'response': {'status': 200, 'body': 'ok', 'content_type': 'text/plain'},
          }),
          200,
        );
      }),
    );
    final bundle = await api.podBundle(pod);
    expect([bundle.html, bundle.css, bundle.js], ['markup', 'style', 'script']);
    final result = await api.podHttp(
      pod.id,
      revision: bundle.revision,
      generation: bundle.generation,
      browser: true,
      request: const PodRequest(method: 'GET', path: '/data'),
    );
    expect(result.response.body, 'ok');
    revision++;
    await expectLater(api.podBundle(pod), throwsFormatException);
  });

  testWidgets('browser access blocks capsule names and stays revocable even if native rendering fails', (
    tester,
  ) async {
    var allowed = true;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path == '/api/pods') {
          return http.Response(
            jsonEncode([
              {'id': 'shop', 'title': 'Shop', 'revision': 8, 'has_browser': true, 'browser': allowed},
            ]),
            200,
          );
        }
        if (!kIsWeb && r.url.path.endsWith('/run')) return http.Response('{"error":"No native view"}', 409);
        expect(r.url.path, '/api/pods/shop/permissions');
        expect(r.method, 'PUT');
        expect(jsonDecode(r.body), {'revision': 8, 'capsule_names': false, 'browser': false});
        allowed = false;
        return http.Response('{}', 200);
      }),
    );
    await tester.pumpWidget(_app(_Session(api), 'shop'));
    await tester.pumpAndSettle();
    final switches = find.byType(TRSwitch);
    expect(tester.widget<TRSwitch>(switches.first).disabled, isTrue);
    expect(tester.widget<TRSwitch>(switches.last).checked, isTrue);
    expect(find.text('Open pod'), kIsWeb ? findsOneWidget : findsNothing);
    await tester.tap(switches.last);
    await tester.pumpAndSettle();
    expect(allowed, isFalse);
    expect(tester.widget<TRSwitch>(switches.first).disabled, isFalse);
    expect(switches, findsNWidgets(kIsWeb ? 2 : 1));
  });

  testWidgets('web browser consent is explicit, mutually exclusive and never launches automatically', (
    tester,
  ) async {
    var names = true;
    var browser = false;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path == '/api/pods') {
          return http.Response(
            jsonEncode([
              {
                'id': 'shop',
                'title': 'Shop',
                'revision': 8,
                'has_browser': true,
                'browser': browser,
                'capsule_names': names,
              },
            ]),
            200,
          );
        }
        expect(r.url.path, '/api/pods/shop/permissions');
        expect(r.method, 'PUT');
        expect(jsonDecode(r.body), {'revision': 8, 'capsule_names': false, 'browser': !names});
        browser = !names;
        names = false;
        return http.Response('{}', 200);
      }),
    );
    await tester.pumpWidget(_app(_Session(api), 'shop'));
    await tester.pumpAndSettle();
    final switches = find.byType(TRSwitch);
    expect(tester.widget<TRSwitch>(switches.last).disabled, isTrue);
    await tester.tap(switches.first);
    await tester.pumpAndSettle();
    for (final action in ['Cancel', 'I understand, allow JavaScript']) {
      await tester.tap(switches.last);
      await tester.pumpAndSettle();
      expect(find.textContaining('previously stored copies'), findsOneWidget);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      expect(browser, action != 'Cancel');
    }
    expect(tester.widget<TRSwitch>(switches.first).disabled, isTrue);
    expect(find.text('Open pod'), findsOneWidget);
  }, skip: !kIsWeb);

  test('pod HTTP encapsulates guest responses and exposes no session in body', () async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'session-test'),
      client: MockClient((r) async {
        expect(r.url.path, '/api/pods/shop/http');
        expect(r.method, 'POST');
        expect(r.headers['authorization'], 'Bearer session-test');
        expect(jsonDecode(r.body), {
          'revision': 4,
          'generation': 2,
          'request': {'method': 'POST', 'path': '/items', 'body': '{}', 'content_type': 'application/json'},
        });
        return http.Response(
          jsonEncode({
            'revision': 4,
            'generation': 2,
            'response': {'status': 404, 'body': 'missing', 'content_type': 'text/plain'},
          }),
          200,
        );
      }),
    );
    final result = await api.podHttp(
      'shop',
      revision: 4,
      generation: 2,
      request: const PodRequest(method: 'POST', path: '/items', body: '{}', contentType: 'application/json'),
    );
    expect(result.response.status, 404);
    expect(result.generation, 2);
    expect(result.response.body, 'missing');
  });
  testWidgets('capsule access requires owner confirmation and can be revoked', (tester) async {
    final session = Scenario.find('pods.counter')!.create();
    addTearDown(session.dispose);
    await tester.pumpWidget(_app(session, 'counter-0'));
    await tester.pumpAndSettle();
    expect((await session.api.pods()).first.capsuleNames, isFalse);
    for (final action in ['Cancel', 'I understand, allow access']) {
      await tester.tap(find.byType(TRSwitch));
      await tester.pumpAndSettle();
      expect(find.textContaining('Revoking access'), findsOneWidget);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      expect((await session.api.pods()).first.capsuleNames, action != 'Cancel');
    }
    await tester.tap(find.byType(TRSwitch));
    await tester.pumpAndSettle();
    expect((await session.api.pods()).first.capsuleNames, isFalse);
  });
  testWidgets('demo counter renders fresh state after each explicit action', (tester) async {
    final session = Scenario.find('pods.counter')!.create();
    addTearDown(session.dispose);
    await tester.pumpWidget(_app(session, 'counter-0'));
    await tester.pumpAndSettle();
    expect(find.text('Count: 3'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '4');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.text('Count: 7'), findsOneWidget);
    await tester.tap(find.text('Subtract'));
    await tester.pumpAndSettle();
    expect(find.text('Count: 6'), findsOneWidget);
  });

  testWidgets('authenticated native form isolates fields; stale reload never replays', (tester) async {
    final requests = <Object?>[];
    var revision = 5;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer test');
        if (request.method == 'GET') {
          expect(request.url.path, '/api/pods');
          return http.Response(
            jsonEncode([
              {'id': 'my pod', 'title': 'Survey', 'revision': revision},
            ]),
            200,
          );
        }
        expect(request.method, 'POST');
        expect(request.url.path, '/api/pods/my%20pod/run');
        requests.add(jsonDecode(request.body));
        if (requests.length == 2) {
          revision++;
          return http.Response('{"error":"stale"}', 409);
        }
        return http.Response(
          jsonEncode({
            'revision': revision,
            'generation': 41,
            'html': '''
<h2>Welcome</h2><ul><li>One <strong>item</strong></li></ul>
<script>unsafe</script><a href="https://example.org">unsafe</a><img src="outside">
<form action="https://example.org"><input type="text" name="answer" value="default">
<input type="hidden" name="id" value="hidden-value"><input type="password" name="ignored">
<button name="other" value="skip">Skip</button><button name="action" value="save" onclick="unsafe">Save answer</button></form>
<form><input type="hidden" name="outside" value="other"><button name="second">Other</button></form>''',
          }),
          200,
        );
      }),
    );
    await tester.pumpWidget(_app(_Session(api), 'my pod'));
    await tester.pumpAndSettle();
    expect(find.text('Welcome'), findsOneWidget);
    expect(find.text('• One item'), findsOneWidget);
    expect(find.textContaining('unsafe'), findsNothing);
    expect(find.text('hidden-value'), findsNothing);
    expect(find.byType(EditableText), findsOneWidget);
    await tester.enterText(find.byType(EditableText), 'updated');
    await tester.tap(find.text('Save answer'));
    await tester.pumpAndSettle();
    expect(find.text('Save answer'), findsNothing);
    expect(requests, hasLength(2));
    await tester.tap(find.text('Reload pod'));
    await tester.pumpAndSettle();
    expect(requests, [
      {'revision': 5, 'generation': null, 'fields': {}},
      {
        'revision': 5,
        'generation': 41,
        'fields': {'answer': 'updated', 'id': 'hidden-value', 'action': 'save'},
      },
      {'revision': 6, 'generation': null, 'fields': {}},
    ]);
  });
}
