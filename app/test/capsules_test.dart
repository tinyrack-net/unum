import 'dart:convert';

import 'package:unum_app/src/pages/capsule_browser.dart';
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

  for (final browser in [false, true]) {
    testWidgets('blocked run (hasBrowser: $browser) cannot execute or ask for access', (t) async {
      supportBrowser();
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
        client: MockClient((r) async {
          expect(r.url.path, '/api/capsules/-/library');
          return http.Response(
            jsonEncode({
              'items': [
                {
                  'id': 'shop',
                  'title': 'Shop',
                  'revision': 1,
                  'has_view': true,
                  'has_browser': browser,
                  'browser': true,
                  'run_allowed': false,
                },
              ],
            }),
            200,
          );
        }),
      );
      await t.pumpWidget(_app(_Session(api), 'shop'));
      await t.pumpAndSettle();
      final l = t.element(find.byType(CapsulesSettings)).l10n;
      expect(find.text(l.capsuleRunBlocked), findsOneWidget);
      expect(find.byType(TRSwitch), findsNothing);
      expect(find.byType(CapsuleBrowser), findsNothing);
      expect(find.text('Open capsule'), findsNothing);
    });
  }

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

  test('paged library rejects a bare list and a mismatched lookup', () async {
    expect(() => CapsulePage.fromJson([]), throwsFormatException);
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient(
        (_) async => http.Response('{"items":[{"id":"other","title":"Other","revision":1}]}', 200),
      ),
    );
    await expectLater(api.capsulePage(id: 'one'), throwsFormatException);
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
          jsonEncode({
            'items': [
              view,
              view,
              {'id': 'job', 'title': 'Example', 'revision': 1, 'has_view': false},
            ],
          }),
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
            jsonEncode({
              'items': [
                {
                  'id': 'job',
                  'title': 'Job',
                  'revision': 1,
                  'has_view': false,
                  'tools': ['run'],
                },
              ],
            }),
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
          }),
          200,
        );
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'job'));
    await t.pumpAndSettle();
    expect(find.text('run'), findsOneWidget);
    expect(find.text('Run the job'), findsOneWidget);
    expect(find.text('Uninstall'), findsOneWidget);
    expect(find.text('Reset data'), findsNothing);
    expect(find.textContaining('Private storage'), findsNothing);
    expect(find.byType(TRSwitch), findsNothing);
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
    final legacy = CapsuleSummary.fromJson(summary);
    expect(legacy.hasBrowser, isFalse);
    expect(legacy.browser, isFalse);
    expect(legacy.internet, isFalse);
    expect(legacy.personalData, isFalse);
    final card = CapsuleSummary.fromJson({
      ...summary,
      'has_view': true,
      'has_browser': true,
      'browser': true,
    });
    expect(card.hasBrowser, isTrue);
    expect(card.browser, isTrue);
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
          'stream': true,
          'request': {'method': 'GET', 'path': '/data'},
        });
        return http.Response(
          jsonEncode({
            'revision': 8,
            'response': {'status': 200, 'body': 'ok', 'content_type': 'text/plain'},
          }),
          200,
        );
      }),
    );
    final bundle = await api.capsuleBundle(card);
    expect(bundle.assets['lib/chart.js'], 'const chart = 1;');
    expect([bundle.html, bundle.css, bundle.js], ['markup', 'style', 'script']);
    final result = await api.capsuleHttp(
      card.id,
      revision: bundle.revision,
      browser: true,
      request: const CapsuleRequest(method: 'GET', path: '/data'),
    );
    expect(result.response.body, 'ok');
    revision++;
    await expectLater(api.capsuleBundle(card), throwsFormatException);
  });

  testWidgets('Run Ask prompts only on open, cancel and stale consent never launch', (t) async {
    supportBrowser();
    var writes = 0;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((r) async {
        if (r.url.path.endsWith('/library')) {
          return http.Response(
            jsonEncode({
              'items': [
                {
                  'has_view': true,
                  'id': 'shop',
                  'title': 'Shop',
                  'has_browser': true,
                  'browser': writes > 0,
                  'revision': writes == 0 ? 1 : 3,
                },
              ],
            }),
            200,
          );
        }
        expect(r.url.path, '/api/capsules/shop/permissions');
        expect(jsonDecode(r.body), {'revision': 1, 'browser': true});
        writes++;
        return http.Response('{}', 200);
      }),
    );
    await t.pumpWidget(_app(_Session(api), 'shop'));
    await t.pumpAndSettle();
    expect(find.byType(TRSwitch), findsNothing);
    expect(find.byType(CapsuleBrowser), findsNothing);
    for (final decision in ['Cancel', 'Allow and open']) {
      await press(t, find.text('Open capsule'));
      expect(writes, 0);
      await press(t, find.text(decision));
    }
    expect(writes, 1);
    expect(find.byType(CapsuleBrowser), findsNothing);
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
          'request': {'method': 'POST', 'path': '/items', 'body': '{}', 'content_type': 'application/json'},
        });
        return http.Response(
          jsonEncode({
            'revision': 4,
            'response': {'status': 404, 'body': 'missing', 'content_type': 'text/plain'},
          }),
          200,
        );
      }),
    );
    final result = await api.capsuleHttp(
      'shop',
      revision: 4,
      request: const CapsuleRequest(
        method: 'POST',
        path: '/items',
        body: '{}',
        contentType: 'application/json',
      ),
    );
    expect(result.response.status, 404);
    expect(result.response.body, 'missing');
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
    final fresh = await session.api.runCapsule('counter-0', revision: 1);
    expect(fresh.html, contains('Count: 3'));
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
            jsonEncode({
              'items': [
                {'has_view': true, 'id': 'my capsule', 'title': 'Survey', 'revision': revision},
              ],
            }),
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
      {'revision': 5, 'fields': {}},
      {
        'revision': 5,
        'fields': {'answer': 'updated', 'id': 'hidden-value', 'action': 'save'},
      },
      {'revision': 6, 'fields': {}},
    ]);
  });
}
