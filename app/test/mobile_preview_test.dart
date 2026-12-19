import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/mobile_preview.dart';

void main() {
  testWidgets('desktop preview changes OS insets without padding the navigator or losing state', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final on = ValueNotifier(false);
    addTearDown(on.dispose);
    const box = Key('safe');
    final nav = GlobalKey<NavigatorState>();
    late MediaQueryData media;
    Widget app(double keyboard) => MaterialApp(
      theme: TinyrackTheme.light(),
      navigatorKey: nav,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(viewInsets: EdgeInsets.only(bottom: keyboard)),
        child: MobilePreview(enabled: on, child: child!),
      ),
      home: Builder(
        builder: (context) {
          media = MediaQuery.of(context);
          return const SafeArea(child: SizedBox.expand(key: box));
        },
      ),
    );
    await t.pumpWidget(app(0));
    final state = nav.currentState;
    final full = t.getRect(find.byKey(box));
    on.value = true;
    await t.pump();
    expect(nav.currentState, same(state));
    expect(find.text('9:41'), findsOneWidget);
    expect(t.getRect(find.byKey(box)), Rect.fromLTRB(full.left, 44, full.right, full.bottom - 34));
    expect(media.systemGestureInsets.bottom, 34);
    await t.pumpWidget(app(250));
    expect(media.viewInsets.bottom, 250);
    expect(media.viewPadding.bottom, 34);
    expect(media.padding.bottom, 0);
    on.value = false;
    await t.pump();
    expect(find.text('9:41'), findsNothing);
    expect(t.getRect(find.byKey(box)), full);
    debugDefaultTargetPlatformOverride = null;
  });
  test('mobile builds do not offer simulation', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(supportsMobilePreview, isFalse);
    }
  });
}
