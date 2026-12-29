import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connection_pill.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));
  final notice = find.text(l.connectionReconnecting);
  final retry = find.text(l.routerRetry);
  final restored = find.text(l.connectionRestored);
  var details = 0, retries = 0;
  Widget host(bool offline) => MaterialApp(
    theme: TinyrackTheme.light(),
    localizationsDelegates: appDelegates,
    home: Center(
      child: ConnectionPill(offline: offline, onDetails: () => details++, onRetry: () => retries++),
    ),
  );
  const tick = Duration(milliseconds: 1);
  const almost = Duration(milliseconds: 999);

  testWidgets('brief outages stay silent, including after the original retry deadline', (tester) async {
    await tester.pumpWidget(host(false));
    await tester.pumpWidget(host(true));
    await tester.pump(almost);
    expect(notice, findsNothing);
    await tester.pumpWidget(host(false));
    expect(restored, findsNothing);
    await tester.pump(const Duration(seconds: 12));
    expect(notice, findsNothing);
    expect(retry, findsNothing);
  });

  testWidgets('details at one second, manual retry at ten despite rebuilds, recovery for one', (
    tester,
  ) async {
    await tester.pumpWidget(host(true));
    await tester.pump(almost);
    expect(notice, findsNothing);
    await tester.pump(tick);
    await tester.tap(notice);
    expect(details, 1);
    await tester.pumpWidget(host(true));
    await tester.pump(const Duration(milliseconds: 8999));
    expect(retry, findsNothing);
    await tester.pump(tick);
    final main = tester.getRect(find.widgetWithText(TRButton, l.connectionReconnecting));
    final action = tester.getRect(find.widgetWithText(TRButton, l.routerRetry));
    final spinner = tester.getRect(find.byType(TRSpinner));
    expect(action.left - main.right, TRLayoutGap.action);
    expect(spinner.center.dy, main.center.dy);
    expect(spinner.top - main.top, TRSpacing.small);
    expect(action.center.dy, main.center.dy);
    expect(retries, 0);
    await tester.tap(retry);
    expect(retries, 1);
    expect(details, 1);
    final before = tester.getRect(find.byType(ConnectionPill));
    await tester.pumpWidget(host(false));
    expect(tester.getRect(find.widgetWithText(TRButton, l.connectionRestored)), before);
    expect(notice, findsNothing);
    expect(retry, findsNothing);
    await tester.pump(almost);
    expect(restored, findsOneWidget);
    await tester.pump(tick);
    expect(restored, findsNothing);
  });

  testWidgets('a second outage gets fresh deadlines and disposal cancels pending work', (tester) async {
    await tester.pumpWidget(host(true));
    await tester.pump(const Duration(seconds: 9));
    final before = tester.getRect(find.byType(ConnectionPill));
    await tester.pumpWidget(host(false));
    expect(tester.getRect(find.widgetWithText(TRButton, l.connectionRestored)), before);
    expect(restored, findsOneWidget);
    await tester.pumpWidget(host(true));
    expect(restored, findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(notice, findsOneWidget);
    expect(retry, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}
