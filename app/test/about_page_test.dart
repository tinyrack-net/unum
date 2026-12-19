import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/about_page.dart';
import 'package:unum_app/src/session.dart';

class _Session implements AppSession {
  @override
  CoreConfig get config => const CoreConfig(baseUrl: 'https://example.test/', token: 'private-token');
  @override
  bool developer = false;
  @override
  Future<void> setDeveloper(bool enabled) async {
    developer = enabled;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  testWidgets('About groups public server info and preserves five-tap developer opt-in', (tester) async {
    PackageInfo.setMockInitialValues(
      appName: 'Unum',
      packageName: 'unum',
      version: '1.2.3',
      buildNumber: '123',
      buildSignature: '',
    );
    final session = _Session();
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AboutPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Unum'), findsOneWidget);
    expect(find.text('https://example.test'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    for (var i = 0; i < 5; i++) {
      expect(session.developer, isFalse);
      await tester.tap(find.text('App version'));
      await tester.pump();
    }
    expect(session.developer, isTrue);
  });
}
