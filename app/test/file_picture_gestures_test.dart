import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/files/picture_gestures.dart';
import 'package:unum_app/src/l10n/localization.dart';

const wide = 'iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAAAAABawyK/AAAAC0lEQVR4nGNggAEAAAoAAX+AdF4AAAAASUVORK5CYII=';
const square = 'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAAAAACMmsGiAAAAC0lEQVR4nGNgwAQAABQAAX3+Hu4AAAAASUVORK5CYII=';
final canvas = find.byType(InteractiveViewer);

/// Top left of the canvas, between the fixed header and tool rail.
var origin = Offset.zero;
TransformationController controller(WidgetTester t) =>
    t.widget<InteractiveViewer>(canvas).transformationController!;

Future<void> showPictures(WidgetTester t, {bool reduced = false}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(400, 800);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final files = [
    for (final png in [wide, square]) FileSource.memory('same.png', base64Decode(png)),
  ];
  for (final file in files) {
    final bytes = await file.read();
    await t.runAsync(() async {
      final stream = MemoryImage(bytes).resolve(ImageConfiguration.empty);
      final done = Completer<void>();
      final listener = ImageStreamListener((frame, _) {
        frame.dispose();
        done.complete();
      }, onError: done.completeError);
      stream.addListener(listener);
      await done.future;
      stream.removeListener(listener);
    });
  }
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TRButton(
              onPressed: () => viewFile(context, files.first, gallery: files),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
  // Size the window so the canvas between the header and the rail is
  // exactly 400 × 800, whatever the chrome measures.
  t.view.physicalSize = Size(400, 1600 - t.getSize(canvas).height);
  await t.pumpAndSettle();
  expect(t.getSize(canvas), const Size(400, 800));
  origin = t.getTopLeft(canvas);
  expect(origin.dy, greaterThan(0));
}

Future<void> doubleTap(WidgetTester t, Offset point) async {
  await t.tapAt(point);
  await t.pump(const Duration(milliseconds: 80));
  await t.tapAt(point);
  await t.pump();
}

void main() {
  test('late image dimensions during pinch do not lose the initial span', () {
    final g = PictureGestures(const TestVSync());
    addTearDown(g.dispose);
    const viewport = Size(400, 800);
    g.layout(viewport, null, false);
    g.down(const PointerDownEvent(pointer: 1, position: Offset(176, 400)));
    g.down(const PointerDownEvent(pointer: 2, position: Offset(224, 400)));
    g.move(const PointerMoveEvent(pointer: 1, position: Offset(170, 400)));
    g.move(const PointerMoveEvent(pointer: 2, position: Offset(230, 400)));
    g.layout(viewport, const Size(160, 96), false);
    g.move(const PointerMoveEvent(pointer: 1, position: Offset(128, 400)));
    g.move(const PointerMoveEvent(pointer: 2, position: Offset(272, 400)));
    g.update(ScaleUpdateDetails(focalPoint: const Offset(200, 400), pointerCount: 2));
    expect(g.scale, 3);
  });

  testWidgets('wide picture centers its short axis through animated zoom, pan and reset', (t) async {
    await showPictures(t);
    final c = controller(t);
    const point = Offset(140, 345);
    await doubleTap(t, origin + point);
    await t.pump(TRMotion.slow ~/ 2);
    expect(c.value.getMaxScaleOnAxis(), inExclusiveRange(1, 2.5));
    expect(c.toScene(point).dx, closeTo(point.dx, .001));
    expect(c.toScene(const Offset(200, 400)).dy, closeTo(400, .001));
    await t.pumpAndSettle();
    await t.drag(canvas, const Offset(-450, 220));
    await t.pumpAndSettle();
    expect(c.toScene(const Offset(400, 400)), const Offset(400, 400));
    await doubleTap(t, origin + point);
    await t.pump(TRMotion.slow ~/ 2);
    expect(c.value.getMaxScaleOnAxis(), inExclusiveRange(1, 2.5));
    await t.pumpAndSettle();
    expect(c.value.isIdentity(), isTrue);
  });

  testWidgets('pinch retains original focus past letterbox, then one finger pans without paging', (t) async {
    await showPictures(t);
    final c = controller(t);
    const focal = Offset(190, 390);
    final a = await t.startGesture(origin + focal - const Offset(20, 0));
    final b = await t.startGesture(origin + focal + const Offset(20, 0));
    for (var distance = 30.0; distance <= 100; distance += 10) {
      await a.moveTo(origin + focal - Offset(distance, 0));
      await b.moveTo(origin + focal + Offset(distance, 0));
      await t.pump();
    }
    expect(c.value.getMaxScaleOnAxis(), closeTo(5, .001));
    expect((c.toScene(focal) - focal).distance, lessThan(.001));
    await b.up();
    await a.moveBy(const Offset(-100, -200));
    await t.pump();
    expect(c.toScene(const Offset(200, 800)).dy, closeTo(500, .001));
    await a.up();
    await t.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
  });

  for (final reduced in [false, true]) {
    testWidgets('switch only mounts incoming file and respects reduced motion: $reduced', (t) async {
      await showPictures(t, reduced: reduced);
      final old = controller(t);
      await doubleTap(t, origin + const Offset(200, 400));
      if (reduced) expect(old.value.getMaxScaleOnAxis(), 2.5);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pump();
      await t.pump();
      expect(canvas, findsOneWidget);
      expect(controller(t), isNot(same(old)));
      expect(controller(t).value.isIdentity(), isTrue);
      await t.pump(TRMotion.slow ~/ 2);
      expect(t.getTopLeft(canvas).dx, reduced ? isZero : greaterThan(0));
      expect(t.getTopLeft(canvas).dy, origin.dy);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.pump();
      await t.pump();
      expect(canvas, findsOneWidget);
      expect(t.getTopLeft(canvas).dx, reduced ? isZero : lessThan(0));
      await t.pumpAndSettle();
      expect(t.getTopLeft(canvas), origin);
    });
  }
}
