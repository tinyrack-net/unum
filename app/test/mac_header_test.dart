import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/window_frame.dart';

import 'capture_scene.dart';

void main() {
  testWidgets('macOS keeps one toggle beside AppKit controls after collapse', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1120, 740);
      await tester.pumpWidget(scene('chat.new'));
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await settle();
      final toggle = find.byType(TRAppShellSidebarToggle);
      expect(find.byType(UnumTitleBar), findsNothing);
      expect(toggle, findsOneWidget);
      final center = tester.getCenter(toggle);
      expect(tester.getTopLeft(toggle).dx, greaterThan(79));
      expect(center.dy, closeTo(26, 3));
      for (var i = 0; i < 2; i++) {
        await tester.tap(toggle);
        await settle();
        expect(toggle, findsOneWidget);
        expect(tester.getCenter(toggle), center);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
