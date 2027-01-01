import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/origin_editor.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/settings.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

class AdminFixture {
  String role = 'admin';
  bool remote = false, mobile = false, supported = true, legacy = false;
  int revision = 4, reads = 0, getStatus = 200, putStatus = 200;
  String? state;
  bool provider = true;
  String origin = ConnectServiceSettings.officialOrigin;
  bool lost = false;
  final writes = <Map<String, dynamic>>[];
  Map<String, dynamic> get snapshot => {
    'state': state ?? (remote || mobile ? 'active' : 'disabled'),
    'push_supported': supported,
    'origin': origin,
    if (provider) 'default_origin': ConnectServiceSettings.officialOrigin,
    'revision': revision,
    'enabled': remote || mobile,
    if (!legacy) 'remote_access_enabled': remote,
    if (!legacy) 'mobile_notifications_enabled': mobile,
  };
  late final api = CoreApi(const CoreConfig(baseUrl: 'https://example.invalid'), client: MockClient(respond));
  Future<http.Response> respond(http.Request r) async {
    expect(r.url.host, 'example.invalid');
    if (r.url.path == '/api/me') {
      expect(r.method, 'GET');
      return http.Response(
        jsonEncode({
          'id': 'demo',
          'email': 'demo@example.invalid',
          'display_name': 'Demo',
          'role': role,
          'status': 'active',
        }),
        200,
      );
    }
    final changingOrigin = r.url.path == '/api/connect/origin';
    if (!changingOrigin) expect(r.url.path, '/api/connect/settings');
    expect(r.followRedirects, isFalse);
    if (r.method == 'GET') {
      expect(changingOrigin, isFalse);
      reads++;
      return http.Response(jsonEncode(snapshot), getStatus);
    }
    expect(r.method, 'PUT');
    final body = jsonDecode(r.body) as Map<String, dynamic>;
    writes.add(body);
    if (putStatus != 200) return http.Response('', putStatus);
    revision++;
    if (changingOrigin) {
      origin = body['origin'] as String;
      remote = mobile = false;
    } else {
      remote = body['remote_access_enabled'] as bool;
      mobile = body['mobile_notifications_enabled'] as bool;
    }
    return http.Response(lost ? '{}' : jsonEncode(snapshot), 200);
  }
}

class _AdminSession extends AppSession {
  _AdminSession(this.api) : super.demo();
  @override
  final CoreApi api;
}

Widget adminApp(AdminFixture f, {Locale? locale, bool dark = false}) {
  final session = _AdminSession(f.api);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/settings',
        builder: (_, _) => Scaffold(body: ConnectSettings(api: f.api)),
        routes: [
          GoRoute(
            path: 'origin',
            builder: (_, state) => Scaffold(
              body: ConnectOriginEditor(session: session, reviewed: state.extra as ConnectServiceSettings),
            ),
            onExit: (_, _) => session.settingsExits.check(SettingsDraft.connectOrigin),
          ),
        ],
      ),
    ],
    initialLocation: '/settings',
  );
  addTearDown(session.dispose);
  addTearDown(router.dispose);
  return MaterialApp.router(
    routerConfig: router,
    debugShowCheckedModeBanner: false,
    locale: locale,
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: appDelegates,
    theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
  );
}

Finder providerSave(AppLocalizations l) =>
    find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave);

Future<AppLocalizations> openAdmin(WidgetTester t, AdminFixture f) async {
  await t.pumpWidget(adminApp(f));
  await t.pumpAndSettle();
  return AppLocalizations.of(t.element(find.byType(ConnectSettings)));
}

void main() {
  Future<void> tap(WidgetTester t, String label) async {
    await t.tap(find.text(label).last);
    await t.pumpAndSettle();
  }

  testWidgets('Older server keeps switches without provider editing', (t) async {
    final f = AdminFixture()..provider = false;
    final l = await openAdmin(t, f);
    expect(find.byType(TRSwitch), findsNWidgets(2));
    expect(find.text(l.connectProvider), findsNothing);
    expect(
      () => ConnectServiceSettings.fromJson(f.snapshot).changeOrigin('https://other.invalid'),
      throwsStateError,
    );
  });

  testWidgets('Provider validates HTTPS, confirms both origins and clears both consents', (t) async {
    final f = AdminFixture()
      ..remote = true
      ..mobile = true;
    final l = await openAdmin(t, f);
    await tap(t, l.connectProvider);
    final save = providerSave(l);
    expect(t.widget<TRIconButton>(save).onPressed, isNull);
    for (final invalid in [
      '',
      'http://example.invalid',
      'https://name@other.invalid',
      'https://bad.invalid/path',
      'https://x.invalid/.',
      'https://bad.invalid?',
      'https://bad.invalid#',
      'https://bad.invalid:0',
      'https://127.1',
      'https://bad.invalid:65536',
    ]) {
      await t.enterText(find.byType(TRTextField), invalid);
      await t.pumpAndSettle();
      expect(find.text(l.connectProviderInvalid), findsOneWidget, reason: invalid);
      expect(t.widget<TRIconButton>(save).onPressed, isNull);
    }
    const next = 'https://other.invalid:8443';
    await t.enterText(find.byType(TRTextField), '$next/');
    await t.pumpAndSettle();
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    final warning = t.widget<Text>(find.textContaining(l.connectProviderWarning));
    expect(warning.data, contains(f.origin));
    expect(warning.data, contains(next));
    expect(find.textContaining(l.connectProviderWarning), findsOneWidget);
    await tap(t, l.commonCancel);
    expect(f.writes, isEmpty);
    await t.tap(save);
    await t.pumpAndSettle();
    await tap(t, l.connectProviderChange);
    expect(f.writes, [
      {'revision': 4, 'origin': next, 'policy': 1},
    ]);
    expect(find.text(l.connectCustom), findsOneWidget);
    expect(t.widgetList<TRSwitch>(find.byType(TRSwitch)).map((s) => s.checked), [false, false]);
    await t.tap(find.byType(TRSwitch).first);
    await t.pumpAndSettle();
    expect(find.text(l.connectAdminRemoteConsent), findsOneWidget);
    expect(find.text(next), findsWidgets);
    expect(f.writes, hasLength(1));
    await tap(t, l.connectAgree);
    expect(f.writes.last['origin'], next);
    expect(f.writes.last['revision'], 5);
    expect(f.remote, isTrue);
    expect(f.mobile, isFalse);
  });

  testWidgets('Restore is a guarded draft, not an immediate write', (t) async {
    final f = AdminFixture()..origin = 'https://custom.invalid';
    final l = await openAdmin(t, f);
    await tap(t, l.connectProvider);
    await tap(t, l.promptRestore);
    expect(
      t.widget<TRTextField>(find.byType(TRTextField)).controller!.text,
      ConnectServiceSettings.officialOrigin,
    );
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await tap(t, l.commonDiscard);
    expect(find.text(l.connectCustom), findsOneWidget);
    expect(f.writes, isEmpty);
  });

  for (final status in [200, 409]) {
    testWidgets('Lost provider response $status retains draft and never replays PUT', (t) async {
      final f = AdminFixture()
        ..putStatus = status
        ..lost = true
        ..origin = 'https://custom.invalid';
      final l = await openAdmin(t, f);
      await tap(t, l.connectProvider);
      await tap(t, l.promptRestore);
      await t.tap(providerSave(l));
      await t.pumpAndSettle();
      await tap(t, l.connectProviderChange);
      expect(find.text(l.connectUncertain), findsOneWidget);
      expect(t.widget<TRIconButton>(providerSave(l)).onPressed, isNull);
      await tap(t, l.routerRetry);
      expect(f.writes, hasLength(1));
      expect(f.reads, 2);
      expect(
        t.widget<TRTextField>(find.byType(TRTextField)).controller!.text,
        ConnectServiceSettings.officialOrigin,
      );
      expect(t.widget<TRIconButton>(providerSave(l)).onPressed, status == 200 ? isNull : isNotNull);
    });
  }

  testWidgets('Remote session never opens a management request', (t) async {
    final client = ConnectReadClient(
      origin: CoreConfig.connectOrigin,
      frames: const Stream.empty(),
      sendFrame: (_) async => fail('unexpected frame'),
    );
    addTearDown(client.close);
    final api = CoreApi(CoreConfig.connect(client));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ConnectSettings(api: api)),
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.text(AppLocalizations.of(t.element(find.byType(ConnectSettings))).connectDirect),
      findsOneWidget,
    );
    expect(await api.connectCapabilities(), (remote: false, mobile: false));
    await expectLater(api.connectSettings(), throwsStateError);
  });

  for (final status in [200, 404, 405]) {
    test('direct capabilities are independent, no settings fallback $status', () async {
      final paths = <String>[];
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://example.invalid'),
        client: MockClient((r) async {
          paths.add('${r.method} ${r.url.path}');
          expect(r.followRedirects, isFalse);
          return http.Response('{"remote_access_enabled":false,"mobile_notifications_enabled":true}', status);
        }),
      );
      expect(await api.connectCapabilities(), (remote: false, mobile: status == 200));
      expect(paths, ['GET /api/connect/capabilities']);
    });
  }
  testWidgets('non-admin deep link does not request settings', (t) async {
    final f = AdminFixture()..role = 'user';
    final l = await openAdmin(t, f);
    expect(find.text(l.viewerDenied), findsOneWidget);
    expect(f.reads, 0);
  });
  for (final status in [200, 404, 405]) {
    testWidgets('legacy servers have no writable fallback $status', (t) async {
      final f = AdminFixture()
        ..legacy = true
        ..getStatus = status
        ..remote = true;
      final l = await openAdmin(t, f);
      expect(find.text(l.connectAdminUpgrade), findsOneWidget);
      expect(find.byType(TRSwitch), findsNothing);
      expect(
        () => ConnectServiceSettings.fromJson(f.snapshot).change(remote: true, mobile: true),
        throwsStateError,
      );
      expect(f.writes, isEmpty);
    });
  }
  test('inconsistent server snapshots and unreviewed changes rejected', () {
    final f = AdminFixture();
    for (final key in ['remote_access_enabled', 'mobile_notifications_enabled', 'enabled']) {
      expect(() => ConnectServiceSettings.fromJson({...f.snapshot, key: true}), throwsFormatException);
    }
    expect(
      () => ConnectServiceSettings.fromJson(f.snapshot..remove('remote_access_enabled')),
      throwsFormatException,
    );
    expect(
      () => ConnectServiceSettings.fromJson(f.snapshot).change(remote: true, mobile: true),
      throwsStateError,
    );
    f.supported = false;
    expect(
      () => ConnectServiceSettings.fromJson(f.snapshot).change(remote: false, mobile: true),
      throwsStateError,
    );
  });
  for (final state in ['managed', 'unavailable', 'disabled']) {
    testWidgets('policy and push support gate controls: $state', (t) async {
      final f = AdminFixture()
        ..state = state
        ..supported = false;
      await openAdmin(t, f);
      final controls = t.widgetList<TRSwitch>(find.byType(TRSwitch));
      expect(controls.first.disabled, state != 'disabled');
      expect(controls.last.disabled, isTrue);
    });
  }
  testWidgets('each service has its own consent and stop. Echo revision and preserve other service', (
    t,
  ) async {
    final f = AdminFixture();
    final l = await openAdmin(t, f);
    Future<void> toggle(int i) async {
      await t.tap(find.byType(TRSwitch).at(i));
      await t.pumpAndSettle();
    }

    await toggle(0);
    await tap(t, l.commonCancel);
    expect(f.writes, isEmpty);
    for (final (index, remote, mobile, confirmation) in [
      (1, false, true, l.connectAdminMobileConsent),
      (0, true, true, l.connectAdminRemoteConsent),
      (1, true, false, l.connectAdminMobileStop),
      (0, false, false, l.connectAdminRemoteStop),
    ]) {
      final count = f.writes.length;
      await toggle(index);
      expect(find.text(confirmation), findsOneWidget);
      expect(f.writes, hasLength(count));
      await tap(t, count < 2 ? l.connectAgree : l.connectAdminStop);
      expect(f.writes, hasLength(count + 1));
      expect(f.writes.last, {
        'enabled': remote || mobile,
        'remote_access_enabled': remote,
        'mobile_notifications_enabled': mobile,
        'revision': 4 + count,
        'origin': f.snapshot['origin'],
        'policy': 1,
      });
    }
  });
  for (final status in [200, 409, 500]) {
    testWidgets('uncertain $status only reconciles with GET', (t) async {
      final f = AdminFixture()
        ..lost = true
        ..putStatus = status;
      final l = await openAdmin(t, f);
      await t.tap(find.byType(TRSwitch).first);
      await t.pumpAndSettle();
      await tap(t, l.connectAgree);
      expect(f.writes, hasLength(1));
      expect(f.reads, 2);
      expect(find.text(l.connectUncertain), findsOneWidget);
    });
  }
}
