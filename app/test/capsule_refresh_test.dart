import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/browser_viewer.dart';
import 'package:unum_app/src/closing_socket_io.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsule_refresh.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/pages/pod_bridge.dart';
import 'package:unum_app/src/pages/pod_browser.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';

const _request = {
  'tool': 'refresh',
  'calls': ['browser_open', 'browser_snapshot'],
  'fetch': <String>[],
  'profile': '00000000-0000-4000-8000-000000000001',
  'profile_name': 'Work',
  'origins': ['https://store.example.com', 'https://reports.example.com'],
  'blockers': [
    {
      'type': 'modal',
      'action': 'dismiss',
      'button': 'Close',
      'message': 'Report\nnot ready',
      'onResolved': 'report_error',
    },
    {'type': 'loading', 'action': 'wait', 'timeoutMs': 5000},
  ],
  'min_interval_seconds': 300,
};

class _Session extends AppSession {
  _Session(this.api) : super.demo() {
    config = api.config;
    addTearDown(dispose);
  }
  @override
  final CoreApi api;
}

/// A server that owns the run. Tests move [state] and read what was asked.
class _Server {
  _Server({this.browser = true, this.refresh = true, this.declared = true, this.hasBrowser = true});
  bool browser, refresh, declared, hasBrowser;
  int revision = 1, generation = 3;
  String state = 'idle';
  int? finishedAt, lastSuccessAt;
  String? message, loginUrl;
  bool offline = false;
  int? refuse;
  String? profileName = 'Work';
  Completer<void>? hold;
  final permissions = <Map<String, dynamic>>[];
  final forced = <bool>[];
  final requests = <Map<String, dynamic>>[];
  int reads = 0, cancels = 0;

  late final api = CoreApi(
    const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
    client: MockClient(_answer),
  );

  PodSummary get pod => PodSummary.fromJson(summary);
  Map<String, dynamic> get summary => {
    'id': 'sales',
    'title': 'Sales',
    'revision': revision,
    'generation': generation,
    'has_view': true,
    'has_browser': hasBrowser,
    'browser': browser,
    'tools': ['refresh'],
    'internet': false,
    'personal_data': false,
    if (declared) ...{
      'refresh': refresh,
      'refresh_request': {..._request, 'profile_name': profileName},
    },
  };

  Future<http.Response> _answer(http.Request r) async {
    http.Response reply(Object data, [int code = 200]) => http.Response(jsonEncode(data), code, request: r);
    if (offline) throw http.ClientException('offline');
    switch (r.url.pathSegments.last) {
      case 'library':
        return reply([summary]);
      case 'permissions':
        final input = jsonDecode(r.body) as Map<String, dynamic>;
        permissions.add(input);
        revision++;
        browser = input['browser'] as bool? ?? browser;
        refresh = input['refresh'] as bool? ?? refresh;
        return reply({});
      case 'refresh':
        if (refuse case final code?) return reply({'error': 'refused'}, code);
        if (r.method == 'DELETE') cancels++;
        if (r.method == 'POST') {
          final input = jsonDecode(r.body) as Map<String, dynamic>;
          if (input['revision'] != revision) return reply({'error': 'changed'}, 409);
          forced.add(input['force'] as bool);
          state = 'running';
        } else {
          if (r.url.queryParameters['revision'] != '$revision') return reply({'error': 'changed'}, 409);
          reads++;
        }
        final answer = {
          'state': state,
          'run': 'run-${forced.length}',
          'started_at': 1,
          'finished_at': finishedAt,
          'last_success_at': lastSuccessAt,
          'generation': generation,
          'message': message,
          'login_url': loginUrl,
        };
        await hold?.future;
        return reply(answer);
      case 'browser' when r.method == 'GET':
        return reply({'revision': revision, 'generation': generation, 'html': '<p>', 'css': '', 'js': ''});
      case 'browser':
        final input = jsonDecode(r.body) as Map<String, dynamic>;
        requests.add(input);
        final sent = input['generation'] as int?;
        final write = (input['request'] as Map)['method'] == 'POST';
        if (sent == null ? write : sent != generation) {
          return reply({'error': 'Capsule changed; reload'}, 409);
        }
        if (write) generation++;
        return reply({
          'revision': revision,
          'generation': generation,
          'response': {'status': 200, 'body': '{"version":$generation}', 'content_type': 'application/json'},
        });
      case 'run':
        return reply({'revision': revision, 'generation': generation, 'html': '<p>Version $generation</p>'});
    }
    fail('${r.method} ${r.url}');
  }
}

/// Responses and channel replies cross several turns of the event loop.
Future<void> flush(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(microseconds: 1));
  }
}

/// Stands in for the desktop WebView and its trusted shell.
class _Shell {
  _Shell(this.tester) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments;
      if (call.method == 'start') {
        id = (args as Map)['id'] as String;
        starts++;
      }
      if (call.method == 'reply') {
        replies.add(jsonDecode(utf8.decode(base64Decode((args as Map)['data'] as String))));
      }
      if (call.method == 'close') closes++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
  static const channel = MethodChannel('net.tinyrack.unum/capsule-desktop');
  final WidgetTester tester;
  final replies = <Object?>[];
  String id = '';
  int starts = 0, closes = 0, _seq = 0;
  TestDefaultBinaryMessenger get messenger => tester.binding.defaultBinaryMessenger;

  Future<void> send(String data) async {
    unawaited(
      messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('message', {'id': id, 'data': data})),
        null,
      ),
    );
    await flush(tester);
  }

  Future<List> fetch(String method, String path, [String? body]) async {
    await send(jsonEncode([++_seq, method, path, body, body == null ? null : 'application/json']));
    return replies.whereType<List>().last;
  }

  Future<void> load() async {
    // The host script is a bundled asset.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await flush(tester);
    await send('ready');
    await send('loaded');
  }

  List<String> get events => [
    for (final reply in replies)
      if (reply case {'refresh': {'state': final String state}}) state,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // A cached asset completes in the fake clock of the test that loaded it.
    rootBundle.clear();
  });

  Future<void> open(WidgetTester t, _Session session) async {
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: CapsulesSettings(session: session, name: 'sales'),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> press(WidgetTester t, String label) async {
    await t.tap(find.text(label).last);
    await settle(t);
  }

  Finder icon(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);

  test('refresh decisions distinguish every blocker field and refuse malformed lists', () {
    RefreshRequest request(Object? rules) => RefreshRequest.fromJson({'tool': 'refresh', 'blockers': rules});
    expect(request(null).fingerprint, request([]).fingerprint);
    final rules = RefreshRequest.fromJson(_request).blockers;
    expect(rules.map((r) => r.toJson()).toList(), _request['blockers']);
    final modal = rules.first.toJson();
    for (final field in ['button', 'message', 'onResolved']) {
      expect(request([modal]).fingerprint, isNot(request([Map.of(modal)..remove(field)]).fingerprint));
    }
    expect(
      request([rules.last.toJson()]).fingerprint,
      isNot(
        request([
          {...rules.last.toJson(), 'timeoutMs': 100},
        ]).fingerprint,
      ),
    );
    for (final bad in [
      modal,
      [null],
      [
        {...modal, 'type': 'other'},
      ],
      [
        {...modal, 'action': 'other'},
      ],
      [
        {...modal, 'onResolved': 'unknown'},
      ],
      [
        {...modal, 'timeoutMs': '10'},
      ],
    ]) {
      expect(() => request(bad), throwsFormatException);
    }
  });

  test('wire fields are optional and malformed declarations are refused', () {
    const old = {'id': 'a', 'title': 'A', 'revision': 1, 'has_view': true};
    final legacy = PodSummary.fromJson(old);
    expect((legacy.refresh, legacy.refreshRequest, legacy.canRefresh), (false, null, false));
    expect(PodSummary.fromJson({...old, 'refresh': true}).canRefresh, isFalse);
    final full = PodSummary.fromJson({...old, 'refresh': true, 'refresh_request': _request});
    expect(full.canRefresh, isTrue);
    expect(full.refreshRequest!.sites, ['https://store.example.com', 'https://reports.example.com']);
    RefreshRequest named(String? name) => RefreshRequest.fromJson({..._request, 'profile_name': name});
    expect(named('Work').fingerprint, named('Home').fingerprint);
    expect((named('Work').available, named(null).available), (true, false));
    expect(RefreshRequest.fromJson({'tool': 'refresh'}).available, isTrue);
    final sending = RefreshRequest.fromJson({
      ..._request,
      'fetch': [
        {
          'methods': ['GET'],
          'url': 'https://read.example.com/',
          'credential': null,
        },
        {'url': 'https://any.example.com/', 'credential': null},
      ],
    });
    expect(sending.fetch, ['https://read.example.com/', 'https://any.example.com/']);
    expect(sending.sends, ['https://any.example.com/']);
    expect(full.refreshRequest!.minInterval, const Duration(minutes: 5));
    expect(
      () => PodSummary.fromJson({
        ...old,
        'refresh_request': {'calls': <String>[]},
      }),
      throwsFormatException,
    );
    expect(() => RefreshStatus.fromJson({'state': 'other', 'generation': 1}), throwsFormatException);
    expect(RefreshStatus.fromJson({'state': 'idle', 'generation': 1}).lastSuccessAt, isNull);
  });

  testWidgets('only view requests may run as long as a chat tool', (t) async {
    final pending = Completer<http.Response>();
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((_) => pending.future),
    );
    var view = false, metadata = false;
    unawaited(
      api
          .podHttp(
            'a',
            revision: 1,
            request: const PodRequest(method: 'GET', path: '/api/x'),
          )
          .then((_) {}, onError: (Object _) => view = true),
    );
    unawaited(api.capsules().then((_) {}, onError: (Object _) => metadata = true));
    await t.pump(const Duration(seconds: 16));
    expect((view, metadata), (false, true));
    await t.pump(const Duration(minutes: 10));
    expect(view, isFalse);
    await t.pump(const Duration(seconds: 30));
    expect(view, isTrue);
  });

  group('bridge', () {
    PodBridge bridge(_Server server, {CapsuleRefresh? refresh}) {
      final queries = SessionQueries(server.api);
      addTearDown(queries.dispose);
      return PodBridge(queries: queries, pod: server.pod, refresh: refresh)..generation = server.generation;
    }

    test('a stale read adopts the new data; a stale write fails once and waits for a read', () async {
      final server = _Server();
      final view = bridge(server);
      server.generation = 9;
      final post = [1, 'POST', '/api/items', '{}', 'application/json'];
      expect((await view.request(post)).first, 409);
      expect(server.requests, hasLength(1), reason: 'a write is never repeated');
      expect((await view.request(post)).first, 409, reason: 'the failed write did not adopt a version');
      expect((await view.request([2, 'GET', '/api/items', null, null])).first, 200);
      expect(server.requests.last['generation'], isNull);
      expect((await view.request(post)).first, 200);
      expect(server.requests.last['generation'], 9);
      expect(view.generation, 10);
    });

    test('a changed or revoked capsule stops the view', () async {
      final server = _Server();
      final view = bridge(server);
      server.generation++;
      server.revision++;
      await expectLater(
        view.request([1, 'POST', '/api/items', null, null]),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 409)),
      );
      final revoked = _Server();
      final other = bridge(revoked);
      revoked.generation++;
      revoked.browser = false;
      await expectLater(other.request([1, 'POST', '/api/items', null, null]), throwsA(isA<ApiException>()));
    });

    test('rejects anything but the two request shapes', () async {
      final server = _Server();
      final view = bridge(server);
      for (final packet in <Object?>[
        null,
        'refresh',
        [1, 'GET', '/api/x'],
        ['1', 'GET', '/api/x', null, null],
        [1, 'DELETE', '/api/x', null, null],
        [1, 'GET', '/other', null, null],
        [1, 'GET', 'https://example.org/', null, null],
        [1, 'GET', '/api/${'x' * 2048}', null, null],
        [1, 'POST', '/api/x', 5, null],
      ]) {
        await expectLater(view.request(packet), throwsFormatException);
      }
      expect(server.requests, isEmpty);
    });

    test('losing the server fails the request but keeps the view', () async {
      final server = _Server();
      final view = bridge(server);
      server.offline = true;
      expect((await view.request([1, 'GET', '/api/x', null, null])).first, 503);
      expect(await view.allowed(), isTrue);
      server.offline = false;
      server.revision++;
      expect(await view.allowed(), isFalse);
    });

    test('public resources name the latest version without unlocking writes', () async {
      final sent = <int?>[];
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
        client: MockClient((r) async {
          sent.add((jsonDecode(r.body) as Map)['generation'] as int?);
          return http.Response(
            jsonEncode({
              'revision': 1,
              'generation': 9,
              'response': {'status': 200, 'body': '', 'content_type': 'text/plain'},
            }),
            200,
          );
        }),
      );
      final queries = SessionQueries(api);
      addTearDown(queries.dispose);
      final refresh = CapsuleRefresh(api: api, id: 'sales', revision: 1)
        ..status = const RefreshStatus(RefreshState.succeeded, generation: 9);
      addTearDown(refresh.dispose);
      final view = PodBridge(
        queries: queries,
        pod: const PodSummary('sales', 'Sales', 1, hasView: true, internet: true),
        refresh: refresh,
      )..generation = 3;
      await view.request([1, 'GET', 'https://cdn.example.org/a.js', null, null]);
      expect(sent, [9]);
      expect(view.generation, 3);
    });

    test('pages see no run, address or profile, and cannot run in a loop', () async {
      expect(
        jsonDecode(
          PodBridge.pageJson(
            const RefreshStatus(RefreshState.loginRequired, run: 'r', loginUrl: 'https://x', finishedAt: 5),
          ),
        ),
        {'state': 'login_required', 'finishedAt': 5, 'message': null},
      );
      final server = _Server();
      expect(jsonDecode(await bridge(server).requestRefresh())['state'], 'idle');
      expect(server.forced, isEmpty);
      final refresh = CapsuleRefresh(api: server.api, id: 'sales', revision: 1);
      addTearDown(refresh.dispose);
      final view = bridge(server, refresh: refresh);
      expect(jsonDecode(await view.requestRefresh())['state'], 'running');
      refresh.status = const RefreshStatus(RefreshState.succeeded);
      await view.requestRefresh();
      await view.requestRefresh();
      expect(server.forced, [true]);
    });
  });

  group('controller', () {
    CapsuleRefresh start(_Server server, {ValueNotifier<int>? reconnected}) {
      final refresh = CapsuleRefresh(api: server.api, id: 'sales', revision: 1, reconnected: reconnected)
        ..attach()
        ..opened();
      addTearDown(refresh.dispose);
      return refresh;
    }

    testWidgets('polls to success, then stops', (t) async {
      final server = _Server();
      final refresh = start(server);
      expect(refresh.busy, isTrue);
      await flush(t);
      expect(server.forced, [false]);
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      expect(server.reads, 1);
      server
        ..state = 'succeeded'
        ..finishedAt = 5000
        ..generation = 4;
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      expect(refresh.status!.state, RefreshState.succeeded);
      expect(refresh.dataAt!.millisecondsSinceEpoch, 5000);
      await t.pump(const Duration(minutes: 1));
      expect(server.reads, 2);
    });

    testWidgets('a failed attempt never dates the data', (t) async {
      final server = _Server();
      final refresh = start(server);
      await flush(t);
      server
        ..state = 'failed'
        ..finishedAt = 9000;
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      expect(refresh.dataAt, isNull);
      server.lastSuccessAt = 1000;
      await refresh.force();
      expect(refresh.dataAt!.millisecondsSinceEpoch, 1000);
    });

    testWidgets('hiding stops reading, returning resumes, and nothing is cancelled', (t) async {
      final server = _Server();
      final refresh = start(server);
      await flush(t);
      refresh.didChangeAppLifecycleState(AppLifecycleState.resumed);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump(const Duration(minutes: 2));
      expect(server.reads, 0);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await flush(t);
      expect(server.reads, 1);
      refresh.detach();
      await t.pump(const Duration(minutes: 2));
      expect((server.reads, server.cancels), (1, 0));
    });

    testWidgets('a reconnect wakes it without repeating a forced request', (t) async {
      final server = _Server();
      final reconnected = ValueNotifier(0);
      final refresh = start(server, reconnected: reconnected);
      await flush(t);
      server
        ..state = 'succeeded'
        ..finishedAt = 5;
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      server.offline = true;
      await refresh.force();
      expect((refresh.offline, server.forced.length), (true, 1));
      server.offline = false;
      reconnected.value++;
      await flush(t);
      expect(refresh.offline, isFalse);
      expect(server.forced, [false], reason: 'only the status is read again');
    });

    testWidgets('a revoked or changed capsule ends with a clear state', (t) async {
      for (final (code, denied, changed) in [(403, true, false), (409, false, true)]) {
        final refresh = start(_Server()..refuse = code);
        await flush(t);
        expect((refresh.denied, refresh.changed, refresh.busy), (denied, changed, false));
        expect(refresh.status!.state, RefreshState.failed);
      }
    });

    testWidgets('disposal while running drops the answer', (t) async {
      final server = _Server()..hold = Completer();
      final refresh = CapsuleRefresh(api: server.api, id: 'sales', revision: 1)
        ..attach()
        ..opened();
      await flush(t);
      refresh.dispose();
      server.hold!.complete();
      await t.pump(const Duration(minutes: 1));
      expect((server.forced.length, server.reads, server.cancels), (1, 0, 0));
    });
  });

  testWidgets('one consent covers browser and refresh, stating the whole scope', (t) async {
    final server = _Server(browser: false, refresh: false);
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    await press(t, 'Open capsule');
    for (final text in [
      'store.example.com',
      'reports.example.com',
      'Open a website',
      'Read the page',
      'Work',
      'Automatically click the button',
      'Report an error after it clears.',
      r'Untrusted site message: "Report\nnot ready"',
      'Untrusted button label: "Close"',
      'Wait for it to disappear.',
      'Time limit: 5000 ms',
      'Each time you open this capsule',
      'runs JavaScript',
    ]) {
      expect(find.textContaining(text), findsWidgets);
    }
    for (final text in ['Automatically click', 'Untrusted site message', 'Time limit:']) {
      final paragraph = t.renderObject<RenderParagraph>(find.textContaining(text));
      expect(paragraph.didExceedMaxLines, isFalse, reason: text);
    }
    await press(t, 'Cancel');
    expect((server.permissions.length, shell.starts), (0, 0));
    await press(t, 'Open capsule');
    await press(t, 'Allow and open');
    expect(server.permissions, [
      {'revision': 1, 'browser': true, 'refresh': true, 'internet': false, 'personal_data': false},
    ]);
    await shell.load();
    expect(server.forced, [false]);
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('declining opens saved data and is remembered for this declaration', (t) async {
    final server = _Server(browser: false, refresh: false);
    final shell = _Shell(t);
    final session = _Session(server.api);
    await open(t, session);
    await press(t, 'Open capsule');
    await press(t, 'Open saved data only');
    expect(server.permissions.single['browser'], true);
    expect(server.permissions.single.containsKey('refresh'), isFalse);
    await shell.load();
    expect((shell.starts, server.forced.length), (1, 0));
    await shell.send('refresh');
    expect(shell.replies.last, {
      'requested': {'state': 'idle', 'finishedAt': null, 'message': null},
    });
    await t.tap(icon('Back'));
    await settle(t);
    await press(t, 'Open capsule');
    expect(find.byType(TRDialog), findsNothing);
    expect(find.byType(PodBrowser), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('the saved view comes first, then the open page learns of new data', (t) async {
    final server = _Server();
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    await press(t, 'Open capsule');
    expect(server.forced, isEmpty, reason: 'nothing runs before the page is up');
    await shell.load();
    expect(find.textContaining('Getting new data'), findsOneWidget);
    expect(shell.events, ['running']);
    expect(await shell.fetch('GET', '/api/sales'), [200, 'application/json', '{"version":3}']);
    server
      ..state = 'succeeded'
      ..finishedAt = DateTime(2026, 5, 4, 9, 30).millisecondsSinceEpoch
      ..generation = 4;
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    expect(shell.events, ['running', 'succeeded']);
    expect(find.textContaining('Data from May 4, 2026'), findsOneWidget);
    expect((await shell.fetch('POST', '/api/sales', '{}')).first, 409);
    expect((await shell.fetch('GET', '/api/sales')).last, '{"version":4}');
    expect((await shell.fetch('POST', '/api/sales', '{}')).first, 200);
    expect(find.byType(PodBrowser), findsOneWidget);
    await t.tap(icon('Refresh'));
    await flush(t);
    expect(server.forced, [false, true]);
    expect(shell.starts, 1, reason: 'the page is not reloaded');
    await t.tap(icon('Back'));
    await settle(t);
    final reads = server.reads;
    await t.pump(const Duration(minutes: 2));
    expect((server.reads, server.cancels), (reads, 0));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('repeated page signals stop the view', (t) async {
    final server = _Server();
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    await press(t, 'Open capsule');
    await shell.load();
    await shell.send('loaded');
    await settle(t);
    expect(find.byType(PodBrowser), findsNothing);
    expect(find.textContaining('The capsule stopped'), findsOneWidget);
    final count = shell.replies.length;
    await shell.send('refresh');
    expect((shell.replies.length, server.forced.length), (count, 1));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  for (final (state, title, action) in [
    ('failed', 'Could not get new data', 'Try again'),
    ('needs_attention', 'Refresh needs your approval', 'Try again'),
    ('login_required', 'Sign in again to get new data', 'Sign in again'),
  ]) {
    testWidgets('$state keeps the page and says how old its data is', (t) async {
      final server = _Server();
      final shell = _Shell(t);
      await open(t, _Session(server.api));
      await press(t, 'Open capsule');
      await shell.load();
      server
        ..state = state
        ..message = 'Reason'
        ..loginUrl = 'https://store.example.com/login'
        ..finishedAt = DateTime(2026, 5, 4).millisecondsSinceEpoch;
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      expect(find.text(title), findsOneWidget);
      expect(find.textContaining('Reason'), state == 'login_required' ? findsNothing : findsOneWidget);
      expect(find.textContaining('Update time unknown'), findsOneWidget);
      expect(find.textContaining('2026'), findsNothing);
      expect(find.text(action), findsOneWidget);
      expect(find.byType(PodBrowser), findsOneWidget);
      if (state == 'failed') {
        await press(t, action);
        expect(server.forced, [false, true]);
      }
      if (state == 'login_required') {
        await t.tap(find.text(action));
        await flush(t);
        final viewer = t.widget<BrowserViewer>(find.byType(BrowserViewer));
        expect(viewer.profile, _request['profile'], reason: 'the ID, never the name');
        expect(viewer.addresses, ['https://store.example.com/login', 'https://store.example.com']);
        expect(find.byType(PodBrowser), findsNothing, reason: 'native views paint above overlays');
        Navigator.of(t.element(find.byType(BrowserViewer))).pop();
        await settle(t);
        expect(find.byType(PodBrowser), findsOneWidget);
        expect(server.forced, [false]);
        viewer.onClosed!(true);
      }
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 30));
    }, skip: Platform.isMacOS);
  }

  testWidgets('a deleted profile is never offered and saved data still opens', (t) async {
    final server = _Server(refresh: false)..profileName = null;
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    expect(find.textContaining('no longer exists'), findsOneWidget);
    final row = find.widgetWithText(TRNavigationRow, 'Refresh when opened');
    await t.ensureVisible(row);
    await t.tap(row);
    await settle(t);
    expect(find.byType(TRDialog), findsNothing);
    await press(t, 'Open capsule');
    expect(find.byType(TRDialog), findsNothing);
    await shell.load();
    expect((shell.starts, server.forced.length, server.permissions.length), (1, 0, 0));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('the toggle asks before granting and is absent without a declaration', (t) async {
    final server = _Server(refresh: false);
    _Shell(t);
    await open(t, _Session(server.api));
    final row = find.widgetWithText(TRNavigationRow, 'Refresh when opened');
    await t.ensureVisible(row);
    await t.tap(row);
    await settle(t);
    expect(find.text('store.example.com'), findsOneWidget);
    await press(t, 'Cancel');
    expect(server.permissions, isEmpty);
    await t.tap(row);
    await settle(t);
    await press(t, 'Allow');
    expect(server.permissions.single['refresh'], true);
    await t.ensureVisible(row);
    await t.tap(row);
    await settle(t);
    expect(server.permissions.last['refresh'], false);

    final old = _Server(declared: false);
    final shell = _Shell(t);
    await t.pumpWidget(const SizedBox.shrink());
    await open(t, _Session(old.api));
    expect(row, findsNothing);
    await press(t, 'Open capsule');
    await shell.load();
    expect((old.forced.length, old.reads), (0, 0));
    expect(find.textContaining('data'), findsNothing);
    await t.tap(icon('Refresh'));
    await settle(t);
    expect(find.byType(PodBrowser), findsOneWidget);
    expect(old.forced, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 30));
  }, skip: Platform.isMacOS);

  testWidgets('a view without scripts shows its new data by itself', (t) async {
    final server = _Server(hasBrowser: false);
    await open(t, _Session(server.api));
    await press(t, 'Open capsule');
    expect(find.text('Version 3'), findsOneWidget);
    expect(server.forced, [false]);
    server
      ..state = 'succeeded'
      ..finishedAt = 5
      ..generation = 4;
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    await settle(t);
    expect(find.text('Version 4'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  test('a sign-in socket ends only after the server has closed it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var closed = false;
    server.transform(WebSocketTransformer()).listen((socket) {
      socket.add([1]);
      socket.listen((_) {}, onDone: () => closed = true);
    });
    await HttpOverrides.runZoned(() async {
      final channel = connectClosing(Uri.parse('ws://127.0.0.1:${server.port}'));
      await channel.ready;
      final messages = StreamIterator(channel.stream);
      expect(await messages.moveNext(), isTrue);
      unawaited(channel.sink.close());
      expect(await messages.moveNext().timeout(const Duration(seconds: 4)), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(closed, isTrue);
    }, createHttpClient: null);
  });
}
