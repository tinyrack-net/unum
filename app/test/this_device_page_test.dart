import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/this_device_page.dart';
import 'package:unum_app/src/session.dart';

void main() {
  testWidgets('This device shows and copies only the normalized server address', (tester) async {
    final session = AppSession.demo()
      ..config = const CoreConfig(baseUrl: 'https://example.test/', token: 'private-token');
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: TRFeedbackRegion(
          semanticLabel: 'Notifications',
          child: Scaffold(body: ThisDeviceSettings(session: session)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('https://example.test'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    final l = tester.element(find.byType(ThisDeviceSettings)).l10n;
    expect(find.text(l.chatPageTurns), findsNothing);
    expect(find.text(l.chatGroupTools), findsNothing);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'] as String;
      return null;
    });
    await tester.tap(find.text('Server address'));
    await tester.pumpAndSettle();
    expect(copied, 'https://example.test');
    expect(find.text('Server address copied.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.text('Server address copied.'), findsNothing);
  });
}
