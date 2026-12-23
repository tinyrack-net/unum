import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

const _url = 'https://unum.example';
const _token = 'saved-session';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

http.Response _html(int status) =>
    http.Response('<html><body>Proxy response</body></html>', status, headers: {'content-type': 'text/html'});

class _Backend implements LocalBackend {
  _Backend({
    Future<http.Response> Function(http.Request)? diagnostics,
    http.Response? status,
    http.Response? projects,
    Future<http.Response>? Function()? probe,
  }) : client = MockClient(
         (request) async => switch (request.url.path) {
           '/api/diagnostics' || '/api/diagnostics/prompt' => await diagnostics!(request),
           '/api/auth/logout' => _html(503),
           '/api/status' =>
             await probe?.call() ??
                 status ??
                 _json({
                   'name': 'Unum',
                   'version': '1.0.0',
                   'configured': true,
                   'auth': {'mode': 'password'},
                   'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
                 }),
           '/api/projects' => projects ?? _json([]),
           '/api/conversations/page' => _html(404),
           '/api/conversations' => _json([]),
           _ => fail('Unexpected request: ${request.url}'),
         },
       );

  @override
  final http.Client client;

  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => fail('Unexpected chat connection');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('prompt inspector', () {
    late AppSession session;
    final calls = <String>[];
    late Future<http.Response> Function(http.Request) respond;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      calls.clear();
      final backend = _Backend(
        diagnostics: (request) async {
          expect(request.headers['authorization'], 'Bearer $_token');
          calls.add(request.method == 'PUT' ? request.body : request.method);
          return respond(request);
        },
      );
      session = AppSession.demo()
        ..config = CoreConfig(baseUrl: _url, token: _token, backend: backend)
        ..developer = true;
      addTearDown(session.dispose);
    });
    http.Response disabled() => _json({'error': 'Diagnostics disabled'}, 403);
    test('restores the lost grant once and caches the fresh prompt', () async {
      respond = (r) async => calls.length == 1
          ? disabled()
          : r.method == 'PUT'
          ? http.Response('', 204)
          : _json({'text': 'fresh'});
      expect(await session.previewPrompt(), 'fresh');
      expect(session.cachedPrompt, 'fresh');
      expect(calls, ['GET', '{"enabled":true}', 'GET']);
    });
    test('does not retry a second denial', () async {
      respond = (r) async => r.method == 'PUT' ? http.Response('', 204) : disabled();
      await expectLater(session.previewPrompt(), throwsA(isA<ApiException>()));
      expect(calls, ['GET', '{"enabled":true}', 'GET']);
    });
    test('other denials do not enable diagnostics', () async {
      respond = (_) async => _json({'error': 'Forbidden'}, 403);
      await expectLater(session.previewPrompt(), throwsA(isA<ApiException>()));
      expect(calls, ['GET']);
    });
    test('disable wins over an in-flight restore', () async {
      final started = Completer<void>();
      final grant = Completer<http.Response>();
      respond = (r) async {
        if (r.method == 'GET') return disabled();
        if (r.body.contains('true')) {
          started.complete();
          return grant.future;
        }
        return http.Response('', 204);
      };
      final preview = expectLater(session.previewPrompt(), throwsA(isA<ApiException>()));
      await started.future;
      final disable = session.setDeveloper(false);
      grant.complete(http.Response('', 204));
      await Future.wait([preview, disable]);
      expect(session.developer, isFalse);
      expect(calls, ['GET', '{"enabled":true}', '{"enabled":false}']);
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

  test('status 503 keeps the saved session offline', () async {
    await checkOpen(_Backend(status: _html(503)), AppStage.unreachable);
  });

  test('HTML instead of status JSON keeps the saved session offline', () async {
    await checkOpen(_Backend(status: _html(200)), AppStage.unreachable);
  });

  test('projects 502 keeps the saved session offline', () async {
    await checkOpen(_Backend(projects: _html(502)), AppStage.unreachable);
  });

  test('proxy HTML 401 on projects does not invalidate the saved session', () async {
    await checkOpen(_Backend(projects: _html(401)), AppStage.unreachable);
  });

  test('session expiration clears the token and requires login', () async {
    final expired = _json({'error': 'session expired; sign in again'}, 401);
    await checkOpen(_Backend(projects: expired), AppStage.login, expectedToken: null);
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

  testWidgets('outage covers but preserves a draft, then restores it on retry', (tester) async {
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
    expect(session.recovery.blocked, isFalse);
    final notice = find.text(currentMessages.connectionReconnecting);
    expect(notice, findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(notice, findsOneWidget);
    expect(DefaultTextStyle.of(tester.element(notice)).style.decoration, isNot(TextDecoration.underline));
    expect(find.byType(TRAlert), findsOneWidget);
    expect(find.text('draft'), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    expect(notice, findsNothing);
    await tester.pump();
    expect(find.text('draft'), findsNothing);
    expect(find.text('Sign out'), findsOneWidget);
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.text('Sign out on this device?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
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
