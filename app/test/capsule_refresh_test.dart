import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
      if (call.method == 'bounds') widths.add((args as Map)['width'] as int);
      if (call.method == 'close') closes++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
  static const channel = MethodChannel('net.tinyrack.unum/capsule-desktop');
  final WidgetTester tester;
  final replies = <Object?>[];
  String id = '';
  final widths = <int>[];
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
    expect(PodSummary.fromJson({...old, 'refresh': true}).canRefresh, isTrue);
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

    group('browser streams', () {
      const id = 'e3d00932-d08a-4ecb-b91b-0d5ec9cc872c';
      const open = [1, 'GET', '/api/items', null, null];
      late PodBridge view;
      late List<Map<String, dynamic>> parts;
      late Future<http.Response> Function() read;
      setUp(() {
        parts = [];
        read = () async => http.Response('revoked', 409);
        final api = CoreApi(
          const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
          client: MockClient((r) async {
            expect(r.method, 'POST');
            expect(r.headers['authorization'], 'Bearer test');
            final data = jsonDecode(r.body) as Map<String, dynamic>;
            if (r.url.path == '/api/capsules/a%20b/browser') {
              expect(data['stream'], true);
              expect(data['request'], {'method': 'GET', 'path': '/api/items'});
              return http.Response(
                jsonEncode({
                  'revision': 5,
                  'generation': 7,
                  'stream': id,
                  'response': {'status': 201, 'body': 'ignored', 'content_type': 'text/plain'},
                }),
                200,
              );
            }
            expect(r.url.path, '/api/capsules/a%20b/browser/stream');
            parts.add(data);
            if (data['cancel'] == true) return http.Response('{"done":true,"chunk":""}', 200);
            return read();
          }),
        );
        final queries = SessionQueries(api);
        addTearDown(queries.dispose);
        view = PodBridge(
          queries: queries,
          pod: const PodSummary('a b', 'A', 5, hasView: true),
          refresh: null,
        );
      });

      test('only a live sequence and the next part can pull; UUID stays private', () async {
        expect(await view.request(open), [201, 'text/plain', '', true]);
        expect(view.generation, 7);
        for (final packet in [
          [2, 'pull', 0],
          [1, 'pull', 1],
          [1, 'cancel', -1],
          [1, 'read', 0],
        ]) {
          await expectLater(view.request(packet), throwsFormatException);
        }
        expect(parts, isEmpty);
        final pending = Completer<http.Response>();
        read = () => pending.future;
        final first = view.request([1, 'pull', 0]);
        await expectLater(view.request([1, 'pull', 0]), throwsFormatException);
        pending.complete(http.Response('{"done":false,"chunk":"YQ=="}', 200));
        expect(await first, [false, 'YQ==']);
        await expectLater(view.request([1, 'cancel', 0]), throwsFormatException);
        read = () async => http.Response('{"done":true,"chunk":"Yg=="}', 200);
        expect(await view.request([1, 'pull', 1]), [true, 'Yg==']);
        await expectLater(view.request([1, 'pull', 2]), throwsFormatException);
        expect(parts, [
          for (var i = 0; i < 2; i++) {'stream': id, 'revision': 5, 'part': i, 'cancel': false},
        ]);
      });

      test('explicit cancel consumes the cursor and failures are not retried', () async {
        await view.request(open);
        expect(await view.request([1, 'cancel', 0]), [true, '']);
        await expectLater(view.request([1, 'pull', 0]), throwsFormatException);
        await view.request([2, 'GET', '/api/items', null, null]);
        await expectLater(view.request([2, 'pull', 0]), throwsA(isA<ApiException>()));
        await expectLater(view.request([2, 'pull', 0]), throwsFormatException);
        view.shutdown();
        await Future<void>.delayed(Duration.zero);
        expect(parts.map((p) => p['cancel']), [true, false]);
      });

      test('interrupted upstream and network loss reject only the reader, without replay', () async {
        await view.request(open);
        read = () async => http.Response('{"code":"interrupted","error":"upstream"}', 502);
        expect(await view.request([1, 'pull', 0]), [false, '']);
        await expectLater(view.request([1, 'pull', 0]), throwsFormatException);
        await view.request([2, 'GET', '/api/items', null, null]);
        read = () async => throw http.ClientException('offline');
        expect(await view.request([2, 'pull', 0]), [false, '']);
        expect(parts, hasLength(2));
      });

      test('shutdown cancels each open cursor only once', () async {
        await view.request(open);
        view.shutdown();
        view.shutdown();
        await Future<void>.delayed(Duration.zero);
        expect(parts.single, {'stream': id, 'revision': 5, 'part': 0, 'cancel': true});
      });

      test('shutdown cancels a late pull at the next part just once', () async {
        await view.request(open);
        read = () async => http.Response('{"done":false,"chunk":"YQ=="}', 200);
        final pending = view.request([1, 'pull', 0]);
        view.shutdown();
        await expectLater(pending, throwsStateError);
        view.shutdown();
        await expectLater(view.request(open), throwsStateError);
        await Future<void>.delayed(Duration.zero);
        expect(parts, [
          {'stream': id, 'revision': 5, 'part': 0, 'cancel': false},
          {'stream': id, 'revision': 5, 'part': 1, 'cancel': true},
        ]);
      });
    });

    testWidgets('only one empty sign-in request can consume a challenge; call is a server POST', (t) async {
      final server = _Server();
      final pending = Completer<String?>();
      var count = 0;
      final refresh = CapsuleRefresh(
        api: server.api,
        id: 'sales',
        revision: 1,
        onSignIn: (_) {
          count++;
          return pending.future;
        },
      )..attach();
      addTearDown(refresh.dispose);
      final view = bridge(server, refresh: refresh);
      Future<Object?> request(String body) async => jsonDecode(
        (await view.request([1, 'POST', '/api/__unum/sign-in', body, 'application/json'])).last as String,
      );
      expect(await request('{}'), containsPair('ok', false));
      refresh.pageStatus.value = refresh.status = const RefreshStatus(RefreshState.loginRequired, run: 'r');
      expect(await request('{"profile":"other"}'), containsPair('error', 'invalid_arguments'));
      expect(count, 0);
      final first = request('{}');
      expect(await request('{}'), containsPair('error', 'busy'));
      pending.complete('cancelled');
      expect(await first, {'ok': false, 'error': 'cancelled'});
      expect(await request('{}'), containsPair('ok', false));
      expect(count, 1);
      expect(server.requests, isEmpty);
      await view.request([2, 'POST', '/api/__unum/call', '{}', 'application/json']);
      expect(server.requests.single['request'], containsPair('path', '/api/__unum/call'));
    });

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
      expect(refresh.pageStatus.value!.finishedAt, 5000);
      await t.pump(const Duration(minutes: 1));
      expect(server.reads, 2);
    });

    testWidgets('an uncertain opening POST only recovers via GET', (t) async {
      final server = _Server()..offline = true;
      final reconnected = ValueNotifier(0);
      final refresh = start(server, reconnected: reconnected);
      await flush(t);
      expect(jsonDecode(PodBridge.pageJson(refresh.pageStatus.value!))['error'], 'offline');
      server.offline = false;
      reconnected.value++;
      await flush(t);
      expect(server.forced, isEmpty);
      expect(server.reads, 1);
      expect(refresh.pageStatus.value!.state, RefreshState.idle);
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
        expect(
          jsonDecode(PodBridge.pageJson(refresh.pageStatus.value!))['error'],
          changed ? 'changed' : 'denied',
        );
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

  testWidgets('Run Ask approves only the view revision, not refresh or policy', (t) async {
    final server = _Server(browser: false, refresh: false);
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    await press(t, 'Open capsule');
    expect(find.textContaining('run JavaScript'), findsOneWidget);
    expect(find.textContaining('store.example.com'), findsNothing);
    await press(t, 'Cancel');
    expect((server.permissions.length, shell.starts), (0, 0));
    await press(t, 'Open capsule');
    await press(t, 'Allow and open');
    expect(server.permissions, [
      {'revision': 1, 'browser': true},
    ]);
    await shell.load();
    expect(server.forced, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('capsule menu hides and restores the same desktop view', (t) async {
    final shell = _Shell(t);
    await open(t, _Session(_Server(refresh: false).api));
    await press(t, 'Open capsule');
    await shell.load();
    await t.tap(find.byType(TRMenu));
    await settle(t);
    expect(shell.closes, 0);
    expect(shell.widths.last, 0);
    await t.tapAt(const Offset(10, 10));
    await settle(t);
    expect(shell.widths.last, greaterThan(0));
    expect((shell.starts, shell.closes), (1, 0));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('Run Auto opens a newer version without saving a grant', (t) async {
    final server = _Server(refresh: false)..revision = 2;
    final shell = _Shell(t);
    final session = _Session(server.api);
    await open(t, session);
    await press(t, 'Open capsule');
    expect(server.permissions, isEmpty);
    await shell.load();
    expect((shell.starts, server.forced.length), (1, 0));
    await shell.send('refresh');
    expect(shell.replies.last, {
      'requested': {'state': 'failed', 'finishedAt': null, 'message': null, 'error': 'denied'},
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
    expect(find.textContaining('Getting new data'), findsNothing);
    expect(find.textContaining('Update time unknown'), findsNothing);
    expect(shell.events, ['running']);
    expect(await shell.fetch('GET', '/api/sales'), [200, 'application/json', '{"version":3}']);
    server
      ..state = 'succeeded'
      ..finishedAt = DateTime(2026, 5, 4, 9, 30).millisecondsSinceEpoch
      ..generation = 4;
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    expect(shell.events, ['running', 'succeeded']);
    expect(find.textContaining('Data from'), findsNothing);
    expect((await shell.fetch('POST', '/api/sales', '{}')).first, 409);
    expect((await shell.fetch('GET', '/api/sales')).last, '{"version":4}');
    expect((await shell.fetch('POST', '/api/sales', '{}')).first, 200);
    expect(find.byType(PodBrowser), findsOneWidget);
    expect(icon('Refresh'), findsNothing);
    await shell.send('refresh');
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
    ('cancelled', 'Refresh cancelled.', 'Try again'),
    ('needs_attention', 'Refresh needs your approval', 'Try again'),
    ('login_required', 'Sign in again to get new data', 'Sign in again'),
  ]) {
    testWidgets('$state keeps the page without a data timestamp', (t) async {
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
      expect(find.text(title), findsNothing);
      expect(shell.events.last, state);
      expect(find.textContaining('Reason'), findsNothing);
      expect(find.textContaining('Update time unknown'), findsNothing);
      expect(find.textContaining('2026'), findsNothing);
      expect(find.text(action), findsNothing);
      expect(find.byType(PodBrowser), findsOneWidget);
      if (state == 'failed') {
        await shell.send('refresh');
        expect(server.forced, [false, true]);
      }
      if (state == 'login_required') {
        await shell.send(jsonEncode([1, 'POST', '/api/__unum/sign-in', '{}', 'application/json']));
        await settle(t);
        expect(find.byType(BrowserViewer), findsNothing);
        expect(find.textContaining('Work'), findsOneWidget);
        await press(t, action);
        await flush(t);
        final viewer = t.widget<BrowserViewer>(find.byType(BrowserViewer));
        expect(viewer.profile, _request['profile'], reason: 'the ID, never the name');
        expect(viewer.addresses, ['https://store.example.com/login', 'https://store.example.com']);
        expect(find.byType(PodBrowser), findsNothing, reason: 'native views paint above overlays');
        viewer.onClosed!(true);
        Navigator.of(t.element(find.byType(BrowserViewer))).pop();
        await settle(t);
        expect(find.byType(PodBrowser), findsOneWidget);
        expect(server.forced, [false]);
        await shell.load();
        expect(shell.events.last, 'idle');
        expect(shell.replies.last, containsPair('refresh', containsPair('signIn', {'ok': true})));
        expect(server.forced, [false]);
      }
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 30));
    }, skip: Platform.isMacOS);
  }

  for (final reason in ['cancelled', 'stale']) {
    testWidgets('host sign-in $reason: no viewer, no forced refresh, no repeated challenge', (t) async {
      final server = _Server();
      final shell = _Shell(t);
      await open(t, _Session(server.api));
      await press(t, 'Open capsule');
      await shell.load();
      server
        ..state = 'login_required'
        ..loginUrl = 'https://store.example.com.evil.test/login';
      await t.pump(const Duration(seconds: 1));
      await flush(t);
      await shell.send(jsonEncode([1, 'POST', '/api/__unum/sign-in', '{}', 'application/json']));
      await settle(t);
      expect(find.textContaining('evil.test'), findsNothing);
      if (reason == 'stale') server.state = 'succeeded';
      await press(t, reason == 'stale' ? 'Sign in again' : 'Cancel');
      expect(find.byType(BrowserViewer), findsNothing);
      await shell.load();
      expect(
        shell.replies.last,
        containsPair('refresh', containsPair('signIn', {'ok': false, 'error': reason})),
      );
      expect(shell.events.last, 'idle');
      expect(server.forced, [false]);
      await t.pumpWidget(const SizedBox.shrink());
    }, skip: Platform.isMacOS);
  }

  testWidgets('a deleted profile is never offered and saved data still opens', (t) async {
    final server = _Server(refresh: false)..profileName = null;
    final shell = _Shell(t);
    await open(t, _Session(server.api));
    expect(find.text('Refresh when opened'), findsNothing);
    expect(find.byType(TRDialog), findsNothing);
    await press(t, 'Open capsule');
    expect(find.byType(TRDialog), findsNothing);
    await shell.load();
    expect((shell.starts, server.forced.length, server.permissions.length), (1, 0, 0));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS);

  testWidgets('no refresh controls without a declaration', (t) async {
    final old = _Server(declared: false);
    final shell = _Shell(t);
    await t.pumpWidget(const SizedBox.shrink());
    await open(t, _Session(old.api));
    expect(find.text('Refresh when opened'), findsNothing);
    await press(t, 'Open capsule');
    await shell.load();
    expect((old.forced.length, old.reads), (0, 0));
    expect(find.textContaining('data'), findsNothing);
    expect(icon('Refresh'), findsNothing);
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
