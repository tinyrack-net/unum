import 'dart:convert';

import 'package:unum_app/src/pages/pod_browser.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session(this.api) : super.demo() {
    addTearDown(dispose);
  }
  @override
  final CoreApi api;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(AppSession session, String id) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(
    body: CapsulesSettings(session: session, name: id),
  ),
);

void main() {
  Finder toggle(String label) => find.widgetWithText(TRNavigationRow, label);
  Future<void> press(WidgetTester tester, Finder target) async {
    if (target.hitTestable().evaluate().isEmpty) {
      await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
    }
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  void supportBrowser() {
    const channel = MethodChannel('net.tinyrack.unum/capsule-desktop');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  testWidgets('personal data needs consent and grant changes never replay submitted forms', (t) async {
    var personalData = false;
    var revision = 2;
    final forms = <Object?>[];
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        expect(r.headers['authorization'], 'Bearer test');
        switch (r.url.path) {
          case '/api/capsules/-/library':
            return http.Response(
              jsonEncode([
                {
                  'has_view': true,
                  'id': 'shop',
                  'title': 'Shop',
                  'revision': revision,
                  'personal_data': personalData,
                },
              ]),
              200,
            );
          case '/api/capsules/shop/permissions':
            expect(r.method, 'PUT');
            personalData = !personalData;
            expect(jsonDecode(r.body), {
              'revision': revision++,
              'internet': false,
              'personal_data': personalData,
            });
            return http.Response('{}', 200);
          case '/api/capsules/shop/run':
            forms.add(jsonDecode(r.body));
            return http.Response(
              jsonEncode({
                'revision': revision,
                'generation': 5,
                'html': '<form><button name="action" value="read">Read report</button></form>',
              }),
              200,
            );
          default:
            fail(r.url.path);
        }
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'shop'));
    await t.pumpAndSettle();
    final data = toggle('Personal data access');
    for (final decision in ['Cancel', 'I understand, allow access']) {
      await press(t, data);
      for (final text in [
        'Only the capsule backend can use Unum tools',
        'external sites',
        'does not erase copies',
        'cannot make it public',
      ]) {
        expect(find.textContaining(text), findsWidgets);
      }
      expect(personalData, isFalse);
      expect(forms, isEmpty);
      await press(t, find.text(decision));
    }
    expect(personalData, isTrue);
    expect(forms, isEmpty);
    await press(t, find.text('Open capsule'));
    expect(forms, [
      {'revision': 3, 'generation': null, 'fields': {}},
    ]);
    await press(t, find.text('Read report'));
    await press(t, data);
    expect(personalData, isFalse);
    expect(forms, hasLength(2));
    expect(forms[1], {
      'revision': 3,
      'generation': 5,
      'fields': {'action': 'read'},
    });
  });

  testWidgets('views with tools keep browser consent separate from the two grants', (t) async {
    supportBrowser();
    var personalData = false;
    var revision = 1;

    var internet = false;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path == '/api/capsules/-/library') {
          return http.Response(
            jsonEncode([
              {
                'has_view': true,
                'id': 'shop',
                'title': 'Shop',
                'revision': revision,
                'has_browser': true,
                'browser': true,
                'tools': ['total', 'add'],
                'internet': internet,
                'personal_data': personalData,
              },
            ]),
            200,
          );
        }
        expect(r.url.path, '/api/capsules/shop/permissions');
        expect(r.method, 'PUT');
        expect(jsonDecode(r.body), {
          'revision': revision,
          'internet': revision <= 2,
          'personal_data': revision >= 2 && revision <= 3,
        });
        personalData = revision >= 2 && revision <= 3;
        internet = revision <= 2;

        revision++;
        return http.Response('{}', 200);
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'shop'));
    await t.pumpAndSettle();
    expect(find.byType(TRSwitch), findsNWidgets(2));
    expect(find.textContaining('This capsule can use Unum tools'), findsOneWidget);
    expect(toggle('Run JavaScript in the browser'), findsNothing);
    final net = toggle('Internet');
    final data = toggle('Personal data access');
    for (final row in [net, data]) {
      expect(t.widget<TRNavigationRow>(row).description, isNull);
    }
    for (final (control, action) in [
      (net, 'I understand, allow access'),
      (data, 'I understand, allow access'),
    ]) {
      for (final decision in ['Cancel', action]) {
        await press(t, control);
        expect(
          find.textContaining(control == data ? 'backend can use Unum tools' : 'previously stored data'),
          findsOneWidget,
        );
        await press(t, find.text(decision));
        expect(t.widget<TRNavigationRow>(control).checked, decision != 'Cancel');
      }
    }
    expect(t.widget<TRNavigationRow>(data).checked, isTrue);
    expect(find.text('Open capsule'), findsOneWidget);
    await press(t, net);

    expect(t.widget<TRNavigationRow>(data).checked, isTrue);
    await press(t, data);
    expect(revision, 5);
    expect(find.text('Open capsule'), findsOneWidget);
  });

  test('large demo library supports paging, description search and off-page detail', () async {
    final session = Scenario.fromUri(Uri.parse('/?demo=settings.capsules&flags=many'))!.create();
    addTearDown(session.dispose);
    final api = session.api;
    final first = await api.capsulePage();
    expect(first.items, hasLength(48));
    expect(first.nextCursor, isNotNull);
    final next = await api.capsulePage(cursor: first.nextCursor);
    expect(next.items.first.id, 'counter-48');
    final search = await api.capsulePage(q: 'CUSTOM STEPS');
    expect(search.items, hasLength(48));
    expect((await api.capsulePage(id: 'counter-99')).items.single.title, 'Counter 100');
    expect((await api.capsulePage(id: 'unknown')).items, isEmpty);
  });

  test('library sends bounded search and opaque cursor; server matches are authoritative', () async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        expect(r.url.queryParameters, {'q': 'A% & _', 'cursor': 'page+/=', 'limit': '48'});
        return http.Response(
          jsonEncode({
            'items': [
              {'id': 'one', 'title': 'Match', 'revision': 2},
            ],
            'next_cursor': 'next',
          }),
          200,
        );
      }),
    );
    final page = await api.capsulePage(q: 'A% & _', cursor: 'page+/=');
    expect(page.items.single.id, 'one');
    expect(page.nextCursor, 'next');
  });

  test('library identifies capsules by id, independently of scheduling names', () async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path == '/api/capsules') return http.Response('["job"]', 200);
        expect(r.url.path, '/api/capsules/-/library');
        const view = {
          'id': 'view',
          'title': 'Example',
          'revision': 1,
          'has_view': true,
          'tools': ['getCount'],
        };
        return http.Response(
          jsonEncode([
            view,
            view,
            {'id': 'job', 'title': 'Example', 'revision': 1, 'has_view': false},
          ]),
          200,
        );
      }),
    );
    expect((await api.capsulePage()).items.map((c) => c.id), ['view', 'job']);
    expect(await api.capsules(), ['job']);
  });

  testWidgets('automation details show tool definitions without permission switches', (t) async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        expect(r.method, 'GET');
        if (r.url.path == '/api/capsules/-/library') {
          return http.Response(
            jsonEncode([
              {
                'id': 'job',
                'title': 'Job',
                'revision': 1,
                'has_view': false,
                'tools': ['run'],
              },
            ]),
            200,
          );
        }
        expect(r.url.path, '/api/capsules/job');
        return http.Response(
          jsonEncode({
            'name': 'job',
            'manifest': {
              'tools': {
                'run': {'description': 'Run the job'},
              },
            },
            'stored_keys': 1,
          }),
          200,
        );
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'job'));
    await t.pumpAndSettle();
    expect(find.text('run'), findsOneWidget);
    expect(find.text('Run the job'), findsOneWidget);
    expect(find.byType(TRSwitch), findsNothing);
  });

  testWidgets('stale grant is never replayed on reload', (t) async {
    var writes = 0;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        switch (r.url.path) {
          case '/api/capsules/-/library':
            return http.Response(
              jsonEncode([
                {'has_view': true, 'id': 'shop', 'title': 'Shop', 'revision': 1 + writes},
              ]),
              200,
            );
          case '/api/capsules/shop/permissions':
            writes++;
            return http.Response('{"error":"stale"}', 409);
          case '/api/capsules/shop/run':
            expect(jsonDecode(r.body), {'revision': 1 + writes, 'generation': null, 'fields': {}});
            return http.Response(
              jsonEncode({'revision': 1 + writes, 'generation': 1, 'html': '<p>Native</p>'}),
              200,
            );
          default:
            fail(r.url.path);
        }
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'shop'));
    await t.pumpAndSettle();
    await press(t, toggle('Internet'));
    await press(t, find.text('I understand, allow access'));
    await press(t, find.text('Reload capsule'));
    expect(writes, 1);
    expect(t.widget<TRNavigationRow>(toggle('Internet')).checked, isFalse);
    expect(find.text('Native'), findsNothing);
    await press(t, find.text('Open capsule'));
    expect(find.text('Native'), findsOneWidget);
  });

  testWidgets('saved capsule card opens the current capsule and returns to the same chat', (t) async {
    final session = Scenario.find('chat.capsule')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('en')),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    final link = find.text('Open capsule · counter-0');
    expect(link, findsOneWidget);
    expect(find.byType(CapsulesSettings), findsNothing);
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
  testWidgets('only successful matching capsule saves produce a shortcut', (t) async {
    final session = Scenario.find('chat.capsule')!.create();
    addTearDown(session.dispose);
    const args = {'capsule': 'counter-0', 'revision': 0};
    const result = '{"id":"counter-0","title":"Counter","revision":1}';
    session.backend.history['demo'] = [
      const UserItem('Make a counter'),
      const ToolItem('1', 'capsule_save', args, ok: false, output: result),
      const ToolItem('2', 'capsule_preview', args, ok: true, output: result),
      const ToolItem('3', 'capsule_save', args, ok: true, output: 'invalid'),
      const ToolItem('4', 'capsule_save', {'capsule': 'different', 'revision': 0}, ok: true, output: result),
      const ToolItem('5', 'capsule_save', {'capsule': 'counter-0', 'revision': 1}, ok: true, output: result),
      const AssistantItem('No change'),
    ];
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('en')),
        child: UnumApp(session: session),
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('Open capsule ·'), findsNothing);
  });
  test('browser bundle and requests use revision-bound owner endpoints', () async {
    const summary = {'id': 'a b', 'title': 'Shop', 'revision': 8};
    final legacy = PodSummary.fromJson(summary);
    expect(legacy.hasBrowser, isFalse);
    expect(legacy.browser, isFalse);
    expect(legacy.internet, isFalse);
    expect(legacy.personalData, isFalse);
    final pod = PodSummary.fromJson({...summary, 'has_view': true, 'has_browser': true, 'browser': true});
    expect(pod.hasBrowser, isTrue);
    expect(pod.browser, isTrue);
    var revision = 8;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        expect(r.headers['authorization'], 'Bearer test');
        expect(r.url.path, '/api/capsules/a%20b/browser');
        if (r.method == 'GET') {
          expect(r.url.query, 'revision=8');
          return http.Response(
            jsonEncode({
              'revision': revision,
              'generation': 3,
              'html': 'markup',
              'css': 'style',
              'js': 'script',
              'assets': {'lib/chart.js': 'const chart = 1;'},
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
    expect(bundle.assets['lib/chart.js'], 'const chart = 1;');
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

  testWidgets('legacy view asks only on open, cancel and stale consent never launch', (t) async {
    supportBrowser();
    var writes = 0;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path.endsWith('/library')) {
          return http.Response(
            jsonEncode([
              {
                'has_view': true,
                'id': 'shop',
                'title': 'Shop',
                'has_browser': true,
                'browser': writes > 0,
                'revision': writes == 0 ? 1 : 3,
              },
            ]),
            200,
          );
        }
        expect(r.url.path, '/api/capsules/shop/permissions');
        expect(jsonDecode(r.body)['revision'], 1);
        expect(jsonDecode(r.body)['browser'], true);
        writes++;
        return http.Response('{}', 200);
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'shop'));
    await t.pumpAndSettle();
    expect(find.byType(TRSwitch), findsNWidgets(2));
    expect(find.byType(PodBrowser), findsNothing);
    for (final decision in ['Cancel', 'Allow and open']) {
      await press(t, find.text('Open capsule'));
      expect(writes, 0);
      await press(t, find.text(decision));
    }
    expect(writes, 1);
    expect(find.byType(PodBrowser), findsNothing);
    expect(find.text('Reload capsule'), findsOneWidget);
  });

  test('capsule HTTP encapsulates guest responses and exposes no session in body', () async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'session-test'),
      client: MockClient((r) async {
        expect(r.url.path, '/api/capsules/shop/http');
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
  testWidgets('demo personal data permission changes leave the counter untouched', (tester) async {
    final session = Scenario.find('capsules.counter')!.create();
    addTearDown(session.dispose);
    await tester.pumpWidget(_app(session, 'counter-0'));
    await tester.pumpAndSettle();
    final data = toggle('Personal data access');
    await press(tester, find.text('Personal data access'));
    await press(tester, find.text('I understand, allow access'));
    expect((await session.api.capsulePage()).items.first.personalData, isTrue);
    await press(tester, data);
    expect((await session.api.capsulePage()).items.first.personalData, isFalse);
    expect(find.text('Count: 3'), findsNothing);
  });
  testWidgets('demo counter renders fresh state after each explicit action', (tester) async {
    final session = Scenario.find('capsules.counter')!.create();
    addTearDown(session.dispose);
    await tester.pumpWidget(_app(session, 'counter-0'));
    await tester.pumpAndSettle();
    expect(find.text('Count: 3'), findsNothing);
    await press(tester, find.text('Open capsule'));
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
          expect(request.url.path, '/api/capsules/-/library');
          expect(request.url.queryParameters, {'id': 'my capsule'});
          return http.Response(
            jsonEncode([
              {'has_view': true, 'id': 'my capsule', 'title': 'Survey', 'revision': revision},
            ]),
            200,
          );
        }
        expect(request.method, 'POST');
        expect(request.url.path, '/api/capsules/my%20capsule/run');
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
    await tester.pumpWidget(_app(_Session(api), 'my capsule'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await press(tester, find.text('Open capsule'));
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
    await tester.tap(find.text('Reload capsule'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
    await press(tester, find.text('Open capsule'));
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
