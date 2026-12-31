import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:unum_app/src/connect/qr.dart';
import 'package:unum_app/src/connect/qr_platform.dart'
    if (dart.library.io) 'package:unum_app/src/connect/qr_platform_io.dart';
import 'package:unum_app/src/connect/qr_scanner.dart';

int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

String _link(int expires) => ConnectInvite.fromJson({
  'v': 1,
  'server_id': '00000000-0000-4000-8000-000000000001',
  'invite_id': '00000000-0000-4000-8000-000000000002',
  'secret': 'A' * 43,
  'fingerprint': 'A' * 43,
  'expires_at': expires,
  'direct_url': 'https://server.example',
  'remote': false,
  'push': true,
}).toLink();

Widget _qr(String link, int expires, {String label = 'Invite'}) => Directionality(
  textDirection: TextDirection.ltr,
  child: Center(
    child: ConnectInviteQr(link: link, expiresAt: expires, semanticsLabel: label),
  ),
);

void main() {
  testWidgets('QR and its accessible label disappear at the earlier deadline', (tester) async {
    final expiry = _now + 10;
    final link = _link(expiry);
    await tester.pumpWidget(_qr(link, expiry + 60));
    expect(find.byType(CustomPaint), findsOneWidget);
    expect(find.bySemanticsLabel('Invite'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('unum:')), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(CustomPaint), findsNothing);
    expect(find.bySemanticsLabel('Invite'), findsNothing);
  });

  testWidgets('replacement cancels old timer and invalid input clears the image', (tester) async {
    final expiry = _now + 60;
    final link = _link(expiry);
    await tester.pumpWidget(_qr(link, expiry - 50));
    await tester.pumpWidget(_qr(link, expiry));
    await tester.pump(const Duration(seconds: 11));
    expect(find.byType(CustomPaint), findsOneWidget);
    await tester.pumpWidget(_qr(link, 0));
    expect(find.byType(CustomPaint), findsNothing);
    await tester.pumpWidget(_qr('unum://connect/v1#bad', expiry));
    expect(find.byType(CustomPaint), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a link passed as a label is never announced', (tester) async {
    final expiry = _now + 60;
    final link = _link(expiry);
    await tester.pumpWidget(_qr(link, expiry, label: link));
    expect(find.bySemanticsLabel(RegExp('unum:')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('paste is available without mounting a camera', (tester) async {
    var pastes = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ConnectQrScanner(
          errorLabel: 'Unavailable',
          onPaste: () => pastes++,
          onInvalid: () => fail('unexpected invalid scan'),
          onInvite: (_) => fail('unexpected scan'),
          builder: (context, start, paste, preview, cancel) {
            expect(start != null, supportsConnectCamera);
            expect(preview, isNull);
            expect(cancel, isNull);
            return Center(
              child: GestureDetector(onTap: paste, child: const Text('Paste')),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('Paste'));
    expect(pastes, 1);
    expect(find.byType(MobileScanner), findsNothing);
  });
}
