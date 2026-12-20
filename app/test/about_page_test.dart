import 'package:flutter/services.dart';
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
  bool get isDemo => false;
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
        home: TRFeedbackRegion(
          semanticLabel: 'Notifications',
          child: Scaffold(body: AboutPage(session: session)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('About'), findsOneWidget);
    expect(find.text('1.2.3'), findsOneWidget);
    expect(find.text('https://example.test'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    final list = find.byType(TRSettingsGroup);
    final inner = tester.getRect(list);
    final rows = find.descendant(of: list, matching: find.byType(TRNavigationRow));
    final lines = find.descendant(
      of: list,
      matching: find.byWidgetPredicate(
        (w) => w is ColoredBox && w.child is SizedBox && (w.child as SizedBox).height == 1,
      ),
    );
    final inset = tester.getRect(rows.first).top - inner.top;
    expect(inset, 0);
    expect(inner.bottom - tester.getRect(rows.last).bottom, closeTo(inset, .01));
    expect(lines, findsNWidgets(rows.evaluate().length - 1));
    for (var i = 0; i < lines.evaluate().length; i++) {
      final line = tester.getRect(lines.at(i));
      expect(line.left, closeTo(inner.left, .01));
      expect(line.right, closeTo(inner.right, .01));
      expect(line.top - tester.getRect(rows.at(i)).bottom, closeTo(inset, .01));
      expect(tester.getRect(rows.at(i + 1)).top - line.bottom, closeTo(inset, .01));
    }
    final position = tester.getTopLeft(find.text('Server address'));
    for (var i = 0; i < 5; i++) {
      expect(session.developer, isFalse);
      await tester.tap(find.text('Unum version'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Server address')), position);
      expect(
        find.textContaining('more taps to enable developer options'),
        i == 2 || i == 3 ? findsOneWidget : findsNothing,
      );
      if (i == 2 || i == 3) {
        expect(find.text('${4 - i} more taps to enable developer options'), findsOneWidget);
      }
    }
    expect(session.developer, isTrue);
    expect(find.text('Developer options enabled.'), findsOneWidget);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'] as String;
      return null;
    });
    await tester.tap(find.text('Server address'));
    await tester.pumpAndSettle();
    expect(copied, 'https://example.test');
    expect(find.text('Developer options enabled.'), findsNothing);
    expect(find.text('Server address copied.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.text('Server address copied.'), findsNothing);
  });
}
