import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/settings.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

class AdminFixture {
  String role = 'admin';
  bool remote = false, mobile = false, supported = true, legacy = false;
  int revision = 4, reads = 0, getStatus = 200, putStatus = 200;
  String? state;
  bool lost = false;
  final writes = <Map<String, dynamic>>[];
  Map<String, dynamic> get snapshot => {
    'state': state ?? (remote || mobile ? 'active' : 'disabled'),
    'push_supported': supported,
    'origin': 'https://connect.unum.tinyrack.net',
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
    expect(r.url.path, '/api/connect/settings');
    expect(r.followRedirects, isFalse);
    if (r.method == 'GET') {
      reads++;
      return http.Response(jsonEncode(snapshot), getStatus);
    }
    expect(r.method, 'PUT');
    final body = jsonDecode(r.body) as Map<String, dynamic>;
    writes.add(body);
    if (putStatus != 200) return http.Response('', putStatus);
    revision++;
    remote = body['remote_access_enabled'] as bool;
    mobile = body['mobile_notifications_enabled'] as bool;
    return http.Response(lost ? '{}' : jsonEncode(snapshot), 200);
  }
}

Future<AppLocalizations> openAdmin(WidgetTester t, AdminFixture f) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: ConnectSettings(api: f.api)),
    ),
  );
  await t.pumpAndSettle();
  return AppLocalizations.of(t.element(find.byType(ConnectSettings)));
}

void main() {
  Future<void> tap(WidgetTester t, String label) async {
    await t.tap(find.text(label).last);
    await t.pumpAndSettle();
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
