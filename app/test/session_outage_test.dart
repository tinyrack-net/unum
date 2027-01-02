import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings.dart';

const _url = 'https://unum.example';
const _token = 'saved-session';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

http.Response _html(int status) =>
    http.Response('<html><body>Proxy response</body></html>', status, headers: {'content-type': 'text/html'});

class _Store extends SettingsStore {
  _Store(this.read);
  final Future<CoreConfig?> Function() read;
  @override
  Future<CoreConfig?> load() => read();
}

http.Response _account(String id) => _json({
  'id': id,
  'email': 'test@example.org',
  'display_name': 'Test',
  'role': 'user',
  'status': 'active',
});

class _Backend implements LocalBackend {
  _Backend({
    Future<http.Response> Function(http.Request)? diagnostics,
    http.Response? status,
    Future<http.Response> Function()? me,
    Future<http.Response> Function()? folders,
    Future<http.Response> Function()? page,
    Future<http.Response>? Function()? probe,
    List<String>? log,
  }) : client = MockClient((request) async {
         log?.add('${request.method} ${request.url.path}');
         return switch (request.url.path) {
           '/api/diagnostics' => await diagnostics!(request),
           '/api/auth/logout' => _html(503),
           '/api/status' =>
             await probe?.call() ??
                 status ??
                 _json({
                   'name': 'Unum',
                   'version': '1.0.0',
                   'configured': true,
                   'auth': {'mode': 'password'},
                   'protocol_version': appProtocolVersion,
                   'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
                 }),
           '/api/me' => await me?.call() ?? _account('a'),
           '/api/projects' => await folders?.call() ?? _json({'items': []}),
           '/api/conversations/page' => await page?.call() ?? _json({'items': []}),
           _ => fail('Unexpected request: ${request.url}'),
         };
       });

  @override
  final http.Client client;

  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => fail('Unexpected chat connection');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('diagnostics grant', () {
    late AppSession session;
    final calls = <String>[];
    late Future<http.Response> Function(http.Request) respond;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      calls.clear();
      final backend = _Backend(
        diagnostics: (request) async {
          expect(request.headers['authorization'], 'Bearer $_token');
          calls.add(request.body);
          return respond(request);
        },
      );
      session = AppSession.demo()
        ..config = CoreConfig(baseUrl: _url, token: _token, backend: backend)
        ..developer = true;
      addTearDown(session.dispose);
    });
    test('is renewed once for concurrent callers', () async {
      respond = (_) async => http.Response('', 204);
      expect(await Future.wait([session.renewDiagnostics(), session.renewDiagnostics()]), [true, true]);
      expect(calls, ['{"enabled":true}']);
    });
    test('is never requested while developer options are off', () async {
      session.developer = false;
      respond = (_) async => fail('unexpected request');
      expect(await session.renewDiagnostics(), isFalse);
      expect(calls, isEmpty);
    });
    test('a denial reaches the caller and can be tried again', () async {
      respond = (_) async => _json({'error': 'Forbidden'}, 403);
      await expectLater(session.renewDiagnostics(), throwsA(isA<ApiException>()));
      respond = (_) async => http.Response('', 204);
      expect(await session.renewDiagnostics(), isTrue);
    });
    test('disable wins over an in-flight renewal', () async {
      final started = Completer<void>();
      final grant = Completer<http.Response>();
      respond = (r) async {
        if (!r.body.contains('true')) return http.Response('', 204);
        started.complete();
        return grant.future;
      };
      final renewal = session.renewDiagnostics();
      await started.future;
      final disable = session.setDeveloper(false);
      grant.complete(http.Response('', 204));
      expect(await renewal, isFalse);
      await disable;
      expect(session.developer, isFalse);
      expect(calls, ['{"enabled":true}', '{"enabled":false}']);
    });
  });

  group('developer mode ends without touching saved prompts on', () {
    late List<String> log;
    late bool expired;
    _Backend backend() => _Backend(
      log: log,
      diagnostics: (_) async => http.Response('', 204),
      me: () async => _account('a'),
      folders: () async =>
          expired ? _json({'error': 'session expired; sign in again'}, 401) : _json({'items': []}),
    );
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'Unum',
        packageName: 'unum',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      log = [];
      expired = false;
    });
    Future<AppSession> ready() async {
      final session = AppSession.demo();
      addTearDown(session.dispose);
      await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend()));
      await session.setDeveloper(true);
      expect((session.stage, session.developer), (AppStage.ready, true));
      return session;
    }

    void untouched() => expect(log.where((r) => r.contains('/api/prompts')), isEmpty);

    testWidgets('sign-out and the next login', (t) async {
      final session = await ready();
      await session.signOut();
      await t.pump(const Duration(seconds: 5));
      expect((session.stage, session.developer), (AppStage.login, false));
      await session.signedIn('new');
      await t.pump();
      expect((session.stage, session.developer), (AppStage.ready, false));
      untouched();
    });
    testWidgets('session expiry', (t) async {
      final session = await ready();
      expired = true;
      await session.unauthorized();
      await t.pump(const Duration(seconds: 10));
      await t.pump(const Duration(seconds: 10));
      expect((session.stage, session.developer), (AppStage.login, false));
      untouched();
    });
    testWidgets('leaving the server', (t) async {
      final session = await ready();
      await session.changeServer();
      await t.pump();
      expect((session.stage, session.developer), (AppStage.connect, false));
      expect(log, contains('PUT /api/diagnostics'));
      untouched();
    });
    testWidgets('opening another server', (t) async {
      final session = await ready();
      await session.open(CoreConfig(baseUrl: 'https://other.example', token: 'other', backend: backend()));
      await t.pump();
      expect((session.stage, session.developer), (AppStage.ready, false));
      untouched();
    });
    testWidgets('app restart, which restores the option', (t) async {
      await ready();
      final config = CoreConfig(baseUrl: _url, token: _token, backend: backend());
      final restarted = AppSession.demo(store: _Store(() async => config));
      addTearDown(restarted.dispose);
      await restarted.boot();
      await t.pump();
      expect((restarted.stage, restarted.developer), (AppStage.ready, true));
      untouched();
    });
  });

  Future<void> checkOpen(_Backend backend, AppStage stage, {String? expectedToken = _token}) async {
    SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token});
    final session = AppSession.demo();
    addTearDown(session.dispose);
    final config = CoreConfig(baseUrl: _url, token: _token, backend: backend);
    await session.open(config);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('core.url'), _url);
    expect(prefs.getString('core.token'), expectedToken);
    expect(session.config!.token, expectedToken);
    expect(session.stage, stage);
  }

  group('boot', () {
    setUp(() => SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token}));
    for (final restore in [true, false]) {
      testWidgets('authenticated ${restore ? 'restore' : 'sign-in'} does not wait for the sidebar', (
        tester,
      ) async {
        final folders = Completer<http.Response>();
        final page = Completer<http.Response>();
        final backend = _Backend(
          me: () async => _account('a'),
          folders: () => folders.future,
          page: () => page.future,
        );
        final session = AppSession.demo();
        addTearDown(session.dispose);
        final config = CoreConfig(baseUrl: _url, token: restore ? _token : null, backend: backend);
        await session.open(config);
        if (!restore) await session.signedIn(_token);
        await tester.pump();
        expect(session.stage, AppStage.ready);
        expect(session.accountId, 'a');
        expect(session.conversations, isNull);
        folders.complete(_json({'items': []}));
        await tester.pump();
        expect(session.conversations, isNull);
        expect(session.recovery.active, isFalse);
        page.complete(_json({'items': []}));
        await tester.pump();
        expect(session.conversations, isEmpty);
      });
    }

    testWidgets('identity timeout never enters anonymously; retry ignores late account', (tester) async {
      final pending = Completer<http.Response>();
      var calls = 0;
      final backend = _Backend(me: () async => ++calls == 1 ? pending.future : _account('new'));
      final session = AppSession.demo();
      addTearDown(session.dispose);
      final opening = session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      await opening;
      expect(session.stage, AppStage.unreachable);
      expect(session.config!.token, _token);
      await session.recovery.retry();
      pending.complete(_account('old'));
      await tester.pump();
      expect(session.stage, AppStage.ready);
      expect(session.accountId, 'new');
      expect(session.recovery.active, isFalse);
    });

    testWidgets('failed settings initialization retries before a server is known', (tester) async {
      PackageInfo.setMockInitialValues(
        appName: 'Unum',
        packageName: 'unum',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      var reads = 0;
      final store = _Store(() async {
        if (++reads == 1) throw const FormatException();
        return CoreConfig(
          baseUrl: _url,
          token: _token,
          backend: _Backend(me: () async => _account('a')),
        );
      });
      final session = AppSession.demo(store: store);
      addTearDown(session.dispose);
      await session.boot();
      expect(session.stage, AppStage.unreachable);
      expect(session.config, isNull);
      await session.recovery.retry();
      await tester.pump();
      expect(session.stage, AppStage.ready);
      expect(session.accountId, 'a');
      expect(session.recovery.active, isFalse);
    });

    testWidgets('late settings read cannot replace a newer login', (tester) async {
      final pending = Completer<CoreConfig?>();
      final session = AppSession.demo(store: _Store(() => pending.future));
      addTearDown(session.dispose);
      final boot = session.boot();
      await tester.pump();
      await session.open(
        CoreConfig(
          baseUrl: _url,
          token: 'new',
          backend: _Backend(me: () async => _account('b')),
        ),
      );
      pending.complete(null);
      await boot;
      await tester.pump();
      expect(session.stage, AppStage.ready);
      expect(session.accountId, 'b');
    });

    testWidgets('persistent sidebar failure does not loop or block recovered chat', (tester) async {
      var pages = 0;
      final backend = _Backend(
        me: () async => _account('a'),
        page: () async {
          pages++;
          return _html(503);
        },
      );
      final session = AppSession.demo();
      addTearDown(session.dispose);
      await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      expect(session.stage, AppStage.ready);
      expect(session.recovery.active, isFalse);
      expect(session.conversationError, isNotNull);
      expect(pages, inInclusiveRange(1, 2));
    });

    testWidgets('sign-out while identifying a new token wins over late success', (tester) async {
      final identity = Completer<http.Response>();
      final backend = _Backend(me: () => identity.future);
      final session = AppSession.demo();
      addTearDown(session.dispose);
      await session.open(CoreConfig(baseUrl: _url, backend: backend));
      final login = session.signedIn('new');
      await tester.pump();
      await session.signOut();
      identity.complete(_account('late'));
      await login;
      expect(session.stage, AppStage.login);
      expect(session.accountId, isNull);
      expect(session.config!.token, isNull);
      expect((await SharedPreferences.getInstance()).getString('core.token'), isNull);
    });

    testWidgets('late list failure cannot affect the next login', (tester) async {
      final pending = Completer<http.Response>();
      final old = _Backend(me: () async => _account('a'), page: () => pending.future);
      final session = AppSession.demo();
      addTearDown(session.dispose);
      await session.open(CoreConfig(baseUrl: _url, token: _token, backend: old));
      await tester.pump();
      await session.signOut();
      await session.open(
        CoreConfig(
          baseUrl: _url,
          token: 'new',
          backend: _Backend(me: () async => _account('b')),
        ),
      );
      await tester.pump();
      pending.complete(_json({'error': 'session expired; sign in again'}, 401));
      await tester.pump();
      expect(session.stage, AppStage.ready);
      expect(session.accountId, 'b');
      expect(session.conversations, isEmpty);
      expect(session.conversationError, isNull);
      expect(session.recovery.active, isFalse);
    });

    testWidgets('malformed sidebar can be retried without replacing the session', (tester) async {
      var bad = true;
      final backend = _Backend(
        me: () async => _account('a'),
        folders: () async => bad ? _json({}) : _json({'items': []}),
      );
      final session = AppSession.demo();
      addTearDown(session.dispose);
      await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
      await tester.pump();
      expect(session.stage, AppStage.ready);
      expect(session.conversationError, isNotNull);
      final login = session.config;
      bad = false;
      await session.refreshConversations();
      expect(session.config, same(login));
      expect(session.conversations, isEmpty);
      expect(session.conversationError, isNull);
    });
  });

  test('status 503 keeps the saved session offline', () async {
    await checkOpen(_Backend(status: _html(503)), AppStage.unreachable);
  });

  test('HTML instead of status JSON keeps the saved session offline', () async {
    await checkOpen(_Backend(status: _html(200)), AppStage.unreachable);
  });

  test('identity 502 keeps the saved session offline', () async {
    await checkOpen(_Backend(me: () async => _html(502)), AppStage.unreachable);
  });

  test('proxy HTML 401 on identity does not invalidate the saved session', () async {
    await checkOpen(_Backend(me: () async => _html(401)), AppStage.unreachable);
  });

  test('session expiration clears the token and requires login', () async {
    final expired = _json({'error': 'session expired; sign in again'}, 401);
    await checkOpen(_Backend(me: () async => expired), AppStage.login, expectedToken: null);
  });

  test('a healthy server restores the saved session', () async {
    await checkOpen(_Backend(), AppStage.ready);
  });

  testWidgets('automatic retries pause in background and recover on resume', (tester) async {
    SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token});
    final session = AppSession.demo();
    var calls = 0;
    final backend = _Backend(probe: () => ++calls <= 2 ? Future.value(_html(503)) : null);
    await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
    await tester.pump(const Duration(seconds: 3));
    expect(calls, 2);
    expect(session.recovery.seconds, 5);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(minutes: 1));
    expect(calls, 2);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls, 3);
    expect(session.stage, AppStage.ready);
    expect(session.recovery.active, isFalse);
    expect(session.config!.token, _token);
    session.dispose();
  });

  testWidgets('offline retry is single-flight and logout invalidates pending success', (tester) async {
    SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token});
    final session = AppSession.demo();
    final pending = Completer<http.Response>();
    var calls = 0;
    final backend = _Backend(probe: () => ++calls == 1 ? Future.value(_html(503)) : pending.future);
    final config = CoreConfig(baseUrl: _url, token: _token, backend: backend);
    await session.open(config);
    expect(session.recovery.seconds, 3);
    final retry = session.recovery.retry();
    await tester.pump();
    await session.recovery.retry();
    expect(calls, 2);
    await session.signOut();
    pending.complete(await _Backend().client.get(config.http('/api/status')));
    await retry;
    expect(session.config!.token, isNull);
    expect(session.signedOut, isTrue);
    expect(session.stage, isNot(AppStage.ready));
    expect((await SharedPreferences.getInstance()).getString('core.token'), isNull);
    session.dispose();
  });

  testWidgets('one timeout and a slow authenticated retry never establish an outage', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final session = AppSession.demo();
    addTearDown(session.dispose);
    final stalled = Completer<http.Response>();
    final folders = Completer<http.Response>();
    var calls = 0;
    final backend = _Backend(
      probe: () => ++calls == 2 ? stalled.future : null,
      folders: () async => calls >= 3 ? folders.future : _json({'items': []}),
    );
    await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
    await tester.pump();
    final login = session.config;
    session.checkConnection();
    session.checkConnection();
    await tester.pump(const Duration(seconds: 8));
    expect(session.recovery.seconds, 3);
    await tester.pump(const Duration(seconds: 3));
    expect(calls, 3);
    await tester.pump(const Duration(seconds: 9));
    expect(session.recovery.busy, isTrue);
    expect(session.recovery.showNotice, isFalse);
    folders.complete(_json({'items': []}));
    await tester.pump();
    expect(session.recovery.active, isFalse);
    expect(session.config, same(login));
    expect(session.stage, AppStage.ready);
  });

  testWidgets('two failed probes confirm loss; API traffic prompts authenticated recovery', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final session = AppSession.demo();
    addTearDown(session.dispose);
    var down = false;
    var checks = 0;
    final backend = _Backend(
      folders: () async {
        checks++;
        return down ? _html(401) : _json({'items': []});
      },
      me: () async => _account('a'),
    );
    await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
    await tester.pump();
    final login = session.config;
    down = true;
    session.checkConnection();
    await tester.pump();
    expect(session.recovery.showNotice, isFalse);
    await tester.pump(const Duration(seconds: 3));
    expect(session.recovery.showNotice, isTrue);
    expect(session.config, same(login));
    expect(session.stage, AppStage.ready);
    final before = checks;
    down = false;
    await session.api.me();
    await tester.pump();
    expect(checks, greaterThan(before));
    expect(session.recovery.active, isFalse);
    expect(session.config, same(login));
    expect(session.accountId, 'a');
  });

  testWidgets('a slow healthy probe and a brief outage stay silent', (tester) async {
    SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token});
    final session = AppSession.demo();
    addTearDown(session.dispose);
    Future<http.Response>? response;
    final backend = _Backend(probe: () => response);
    await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
    final healthy = await backend.client.get(Uri.parse('$_url/api/status'));
    final pending = Completer<http.Response>();
    response = pending.future;
    session.checkConnection();
    await tester.pump(const Duration(seconds: 3));
    expect(session.recovery.busy, isTrue);
    expect(session.recovery.showNotice, isFalse);
    pending.complete(healthy);
    await tester.pump();
    expect(session.recovery.active, isFalse);

    response = Future.value(_html(503));
    session.checkConnection();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1900));
    expect(session.recovery.showNotice, isFalse);
    response = null;
    await session.recovery.retry();
    await tester.pump(const Duration(seconds: 10));
    expect(session.recovery.active, isFalse);
    expect(session.recovery.showNotice, isFalse);
  });

  testWidgets('sustained outage keeps the draft interactive through manual retry', (tester) async {
    SharedPreferences.setMockInitialValues({'core.url': _url, 'core.token': _token});
    final session = AppSession.demo();
    var down = false;
    final backend = _Backend(probe: () => down ? Future.value(_html(503)) : null);
    await session.open(CoreConfig(baseUrl: _url, token: _token, backend: backend));
    await tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        localizationsDelegates: appDelegates,
        home: RecoveryLayer(session: session, child: const Text('draft')),
      ),
    );
    final draft = tester.element(find.text('draft'));
    down = true;
    await expectLater(session.api.status(), throwsA(isA<ApiException>()));
    await tester.pump();
    expect(session.recovery.active, isTrue);
    final notice = find.text(currentMessages.connectionReconnecting);
    expect(notice, findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(notice, findsOneWidget);
    expect(find.byType(TRAlert), findsNothing);
    final expectedTop = TRPaneHeader.restingHeightOf(tester.element(notice)) + TRLayoutGap.action;
    expect(
      tester.getTopLeft(find.widgetWithText(TRButton, currentMessages.connectionReconnecting)).dy,
      expectedTop,
    );
    await tester.tap(notice);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(currentMessages.outageDetails), findsOneWidget);
    expect(find.text(_url), findsOneWidget);
    Navigator.of(tester.element(find.text(_url))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(tester.element(find.text('draft')), same(draft));
    expect(find.text('Sign out'), findsNothing);
    down = false;
    await tester.tap(find.text(currentMessages.routerRetry));
    await tester.pumpAndSettle();
    expect(session.recovery.active, isFalse);
    expect(tester.element(find.text('draft')), same(draft));
    expect(session.config!.token, _token);
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });
}
