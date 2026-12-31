import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:unum_app/src/connect/qr_scanner.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

import 'capture_fonts.dart';

String _sample(int value) => base64Url.encode(List.filled(32, value)).replaceAll('=', '');

ConnectInvite _example({bool trusted = false, bool direct = false, bool expired = false}) {
  // Model an invitation valid at review time but expired at confirmation.
  final now = DateTime.now();
  final issued = expired ? now.subtract(const Duration(minutes: 10)) : now;
  return ConnectInvite.fromJson({
    'v': 1,
    'server_name': '우리 집 Unum',
    'server_id': '01234567-0123-4123-8123-012345678901',
    'invite_id':
        '01234567-0123-4123-8123-01234567890${trusted
            ? 5
            : expired
            ? 4
            : direct
            ? 3
            : 2}',
    'secret': _sample(7),
    'fingerprint': _sample(8),
    'expires_at': trusted && const int.fromEnvironment('REVIEW_EXPIRY') > 0
        ? const int.fromEnvironment('REVIEW_EXPIRY')
        : issued.millisecondsSinceEpoch ~/ 1000 + 120,
    if (direct)
      'direct_url': 'https://home.example'
    else
      'relay_url': trusted
          ? const String.fromEnvironment(
              'UNUM_CONNECT_ORIGIN',
              defaultValue: 'https://connect.unum.tinyrack.net',
            )
          : 'https://relay.example',
    'remote': !direct,
    'push': direct,
  }, now: issued);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final dark in [false, true]) {
    final tag = dark ? 'mobile-dark' : 'mobile-light';
    testWidgets('ConnectPage ko $tag', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final key = GlobalKey();
      final targets = <Uri>[];
      late Completer<void> done;
      late void Function(String) claimed;
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('ko'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: appDelegates,
            theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
            home: ConnectPage(
              onConnect: (_, _) async => fail('unexpected address submission'),
              onPair: (_, endpoint, onClaimed) {
                targets.add(endpoint);
                claimed = onClaimed;
                done = Completer<void>();
                return (done: done.future, cancel: () => done.complete());
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = t.element(find.byType(ConnectPage)).l10n;
      expect(l.pairReview, '로그인 확인');
      ConnectQrScanner input() => t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner));
      Future<void> confirm() async {
        final button = find.text(l.pairConfirm);
        await t.ensureVisible(button);
        await t.tap(button);
        await t.pumpAndSettle();
      }

      Future<void> snap(String name) async {
        expect(t.takeException(), isNull);
        for (final hidden in [_sample(7), 'unum://', '01234567-0123-4123-8123-012345678902']) {
          expect(find.textContaining(hidden, skipOffstage: false), findsNothing);
        }
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final saved = await t.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          final file = File('../out/captures/link-final/$name-$tag.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
          return true;
        });
        expect(saved, isTrue);
      }

      expect(find.text(l.pairPaste), findsOneWidget);
      expect(find.text(l.pairScan), findsOneWidget);
      await snap('01-initial');
      await t.tap(find.text(l.pairPhoneAddress));
      await t.pumpAndSettle();
      await snap('01-address');
      await t.tap(find.text(l.pairPhoneAddress));
      await t.pumpAndSettle();
      // Only inject parsed results. Never open a camera, build a QR or read the clipboard.
      input().onInvite(_example());
      await t.pumpAndSettle();
      expect(find.textContaining('https://relay.example'), findsOneWidget);

      expect(find.text(l.connectPush), findsNothing);
      expect(targets, isEmpty);
      await snap('02-remote-review');
      await t.tap(find.text(l.pairPhoneDetails));
      await t.pumpAndSettle();
      expect(find.textContaining(_sample(8)), findsOneWidget);
      await snap('02-details');
      await t.ensureVisible(find.text(l.commonCancel));
      await t.tap(find.text(l.commonCancel));
      await t.pumpAndSettle();
      final invite = _example(trusted: true);
      input().onInvite(invite);
      await t.pumpAndSettle();
      expect(targets.single.host, invite.relayUrl!.host);
      expect(find.text(l.pairConnecting), findsOneWidget);
      await snap('03-connecting');
      claimed(_sample(9));
      await t.pumpAndSettle();
      expect(find.text(l.pairWaiting), findsOneWidget);
      expect(find.text(l.loginWaitHint), findsOneWidget);
      expect(find.textContaining(RegExp(r'\b[0-9]{3} [0-9]{3}\b')), findsNothing);
      await snap('04-waiting');
      done.completeError(StateError('mock failure'));
      await t.pumpAndSettle();
      expect(find.text(l.pairPhoneFailure), findsOneWidget);
      await snap('05-failure');
      input().onInvalid();
      await t.pumpAndSettle();
      expect(find.text(l.pairPhoneInvalid), findsOneWidget);
      await snap('06-invalid');
      input().onInvite(_example(direct: true));
      await t.pumpAndSettle();
      expect(find.textContaining('https://home.example'), findsOneWidget);
      expect(find.text(l.connectPush), findsOneWidget);
      await snap('07-direct-review');
      await confirm();
      expect(targets.last.toString(), 'wss://home.example/connect/v1/pair');
      await t.tap(find.text(l.commonCancel));
      await t.pumpAndSettle();
      input().onInvite(_example(expired: true));
      await t.pumpAndSettle();
      await confirm();
      expect(targets, hasLength(2));
      expect(find.text(l.pairPhoneExpired), findsOneWidget);
      await snap('08-expired');
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
