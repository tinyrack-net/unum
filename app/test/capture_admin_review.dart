import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/session.dart';

import 'capture_fonts.dart';

const phone = '12345678-1234-4234-8234-123456789abc';

class AccountPreview extends AppSession {
  AccountPreview(this.remote) : super.demo();
  final bool remote;
  final calls = <String>[];
  @override
  late final CoreApi api = CoreApi(
    const CoreConfig(baseUrl: 'https://preview.invalid', token: 'fixture'),
    client: MockClient((r) async {
      calls.add(r.url.path);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final body = switch (r.url.path) {
        '/api/me' => {
          'id': '12345678-1234-4234-8234-123456789abc',
          'email': 'min@example.com',
          'display_name': '김민서',
          'role': 'user',
          'status': 'active',
        },
        '/api/devices' => [],
        '/api/sessions' => [
          for (final (i, name) in ['Windows PC', 'Galaxy S25', 'iPhone 16 Pro'].indexed)
            {
              'name': name,
              'id': i == 1 ? phone : '12345678-1234-4234-8234-123456789ab$i',
              'created_at': now - 86400 * (i + 2),
              'last_seen': now - [0, 300, 86400][i],
              'current': i == 0,
            },
        ],
        '/api/connect/capabilities' => {
          'remote_access_enabled': remote,
          'mobile_notifications_enabled': false,
        },
        _ => throw StateError('unexpected request'),
      };
      return http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        200,
        headers: {'content-type': 'application/json'},
      );
    }),
  );
}

void main() => captureAdmin();
void captureAdmin() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final mobile in [true, false]) {
    for (final dark in [false, true]) {
      for (final remote in [false, true]) {
        final tag = '${mobile ? 'mobile' : 'desktop'}-${dark ? 'dark' : 'light'}';
        testWidgets('account $tag remote=$remote', (t) async {
          t.view.devicePixelRatio = 1;
          t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
          addTearDown(t.view.reset);
          final session = AccountPreview(remote);
          addTearDown(session.dispose);
          final key = GlobalKey();
          await t.pumpWidget(
            RepaintBoundary(
              key: key,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                locale: const Locale('ko'),
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: appDelegates,
                theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
                home: Scaffold(body: AccountSettings(session: session)),
              ),
            ),
          );
          await t.pumpAndSettle();
          Future<void> snap(String label) async {
            expect(t.takeException(), isNull);
            if (!const bool.fromEnvironment('ACCOUNT_CAPTURE')) return;
            final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            await t.runAsync(() async {
              final image = await boundary.toImage();
              final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
              image.dispose();
              final file = File('../out/captures/v156-account-final/$label-$tag.png');
              await file.parent.create(recursive: true);
              await file.writeAsBytes(bytes!.buffer.asUint8List());
            });
          }

          final l = t.element(find.byType(AccountSettings)).l10n;
          expect(find.text(l.linkDevice), remote ? findsOneWidget : findsNothing);
          expect(find.text(l.settingsDevices), findsOneWidget);
          expect(find.text('Galaxy S25'), findsOneWidget);
          expect(session.calls, contains('/api/connect/capabilities'));
          expect(session.calls, isNot(contains('/api/connect/settings')));
          await snap(remote ? '02-login' : '01-local');
          if (remote) {
            final row = find.byKey(const ValueKey('session-$phone'));
            await t.ensureVisible(row);
            await t.pumpAndSettle();
            await t.tap(row);
            await t.pumpAndSettle();
            expect(find.text(l.linkRegistered), findsOneWidget);
            await snap('03-detail');
          }
          await t.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}
