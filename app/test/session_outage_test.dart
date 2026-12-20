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
  _Backend({http.Response? status, http.Response? projects, Future<http.Response>? Function()? probe})
    : client = MockClient(
        (request) async => switch (request.url.path) {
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
    await tester.pump(const Duration(seconds: 10));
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
