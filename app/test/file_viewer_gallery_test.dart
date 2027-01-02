import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsule_browser.dart' show StaticHtmlSurface;

class _InfoApi implements CoreApi {
  @override
  CoreConfig get config => const CoreConfig(baseUrl: 'test');
  int lookups = 0;
  List<FileTransfer>? transfers;
  @override
  Future<FileTransfer> fileDetail(String id) async {
    lookups++;
    if (transfers == null) throw const ApiException(503, 'private');
    final original = transfers!.reversed.where((t) => t.file.id == id).firstOrNull;
    if (original == null) throw const ApiException(404, 'missing');
    return original;
  }

  @override
  Future<List<int>> attachmentBytes(String id) async => [65];
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

FileTransfer _transfer(String? title, {String id = 'a', bool kept = false}) => FileTransfer.fromJson({
  'file': {'name': 'a.txt', 'id': id, 'mime': 'text/plain', 'size': 1},
  'sent_at': 1,
  'received': true,
  'conversation': 'origin',
  'title': title,
  'kept': kept,
  if (!kept) 'expires_at': 2000000000,
});

FileSource photo(String name) => FileSource.memory(
  name,
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  ),
);

Future<void> open(
  WidgetTester tester,
  FileSource file,
  List<FileSource> gallery, {
  double width = 390,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 800);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: FileWorkspace(
          child: Builder(
            builder: (context) => Center(
              child: TRButton(
                onPressed: () => viewFile(context, file, gallery: gallery),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

final rail = find.byType(TRViewerToolbar);

/// Runs a rail command, through the overflow menu on compact rails.
Future<void> command(WidgetTester t, String label) async {
  final button = find.descendant(
    of: rail,
    matching: find.byWidgetPredicate((w) => w is TRIconButton && w.label == label),
  );
  if (button.evaluate().isEmpty) {
    await t.tap(find.descendant(of: rail, matching: find.byIcon(LucideIcons.ellipsis)));
    await t.pumpAndSettle();
    await t.tap(find.text(label).last);
  } else {
    await t.tap(button);
  }
  await t.pumpAndSettle();
}

Future<void> showDetails(WidgetTester t) async {
  if (find.byIcon(LucideIcons.info).evaluate().isEmpty) {
    await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
    await t.pumpAndSettle();
  }
  await t.tap(find.byIcon(LucideIcons.info));
}

FileSource sampleModel(WidgetTester t) {
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMessageHandler('flutter/assets', (message) async {
    if (utf8.decode(message!.buffer.asUint8List()) == 'assets/model/viewer.js') {
      return ByteData(1);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));
  return FileSource.memory('triangle.obj', utf8.encode('v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3'));
}

void main() {
  if (kIsWeb) {
    testWidgets('model iframe is shielded through menu and info until dismissal', (t) async {
      final model = sampleModel(t);
      await open(t, model, [model], width: 1200);
      final frame = find.byType(HtmlElementView);
      final original = t.element(frame);
      final menu = find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu));
      await t.tap(menu);
      await t.pumpAndSettle();
      expect(frame, findsNWidgets(2));
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(t.element(frame), same(original));
      await showDetails(t);
      await t.pumpAndSettle();
      expect(find.byType(TRDrawer), findsOneWidget);
      expect(frame, findsNWidgets(2));
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(t.element(frame), same(original));
    });
  }

  testWidgets('model takes the first drag and gallery arrows still change files', (t) async {
    const desktop = MethodChannel('net.tinyrack.unum/capsule-desktop');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(desktop, (call) async => call.method == 'supported' ? true : null);
    addTearDown(() => messenger.setMockMethodCallHandler(desktop, null));
    final model = sampleModel(t);
    await open(t, model, [model, photo('next.png')]);
    final surface = find.byType(StaticHtmlSurface);
    final element = t.element(surface);
    expect(t.widget<StaticHtmlSurface>(surface).interactive, isTrue);
    expect(find.text('Drag to rotate'), findsOneWidget);
    await t.dragFrom(t.getCenter(surface), const Offset(-180, 0));
    await t.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(t.element(surface), same(element));
    await command(t, 'Reset view');
    expect(t.element(surface), isNot(same(element)));
    await command(t, 'Next file');
    expect(find.text('2 / 2'), findsOneWidget);
    await command(t, 'Previous file');
    expect(find.text('1 / 2'), findsOneWidget);
    expect(surface, findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final width in [390.0, 1800.0]) {
    testWidgets('chat info resolves by id on demand and opens the original conversation at $width', (
      t,
    ) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 800);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final original = _transfer('Original');
      final api = _InfoApi()..transfers = [_transfer('Resend'), original, _transfer('Other', id: 'b')];
      final source = FileSource.attachment(api, original.file);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
              body: FileWorkspace(
                child: Builder(
                  builder: (context) =>
                      TRButton(onPressed: () => viewFile(context, source), child: const Text('open')),
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/c/origin',
            builder: (_, _) => const Scaffold(body: Text('At origin')),
          ),
        ],
      );
      addTearDown(router.dispose);
      await t.pumpWidget(
        MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      expect(api.lookups, 0);
      if (find.byIcon(LucideIcons.info).evaluate().isEmpty) {
        await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
        await t.pumpAndSettle();
        expect(api.lookups, 0);
      }
      await showDetails(t);
      await t.pumpAndSettle();
      expect(api.lookups, 1);
      expect(find.textContaining('Auto-delete:'), findsOneWidget);
      await t.tap(find.text('Original'));
      await t.pumpAndSettle();
      expect(find.text('At origin'), findsOneWidget);
      expect(find.byIcon(LucideIcons.info), findsNothing);
    });
  }

  testWidgets('gallery metadata survives a deleted chat without a lookup or link', (t) async {
    final api = _InfoApi();
    final deleted = _transfer(null, kept: true);
    final source = FileSource.attachment(api, deleted.file, transfer: deleted);
    await open(t, source, [source]);
    await showDetails(t);
    await t.pumpAndSettle();
    expect(api.lookups, 0);
    expect(find.text('Keep forever'), findsOneWidget);
    final row = find.ancestor(of: find.text('Deleted chat'), matching: find.byType(TRNavigationRow));
    expect(t.widget<TRNavigationRow>(row).onPressed, isNull);
  });

  testWidgets('failed and missing timeline entries leave local details visible', (t) async {
    final api = _InfoApi();
    final source = FileSource.attachment(api, _transfer('Gone').file);
    await open(t, source, [source]);
    for (final data in [null, <FileTransfer>[]]) {
      api.transfers = data;
      await showDetails(t);
      await t.pumpAndSettle();
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.text('TXT · text/plain'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }
    expect(api.lookups, 2);
  });

  final canvas = find.byType(InteractiveViewer);
  TransformationController transform(WidgetTester t) =>
      t.widget<InteractiveViewer>(canvas).transformationController!;
  Future<void> doubleTap(WidgetTester t, Offset point) async {
    await t.tapAt(point);
    await t.pump(const Duration(milliseconds: 80));
    await t.tapAt(point);
    await t.pumpAndSettle();
  }

  for (final width in [320.0, 1280.0]) {
    testWidgets('gallery opens by identity, respects edges and closes at $width', (t) async {
      final files = [photo('same.png'), photo('same.png'), photo('last.png')];
      await open(t, files[1], files, width: width);
      expect(find.text('2 / 3'), findsOneWidget);
      files.clear();
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      expect(find.text('last.png'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
      await t.tap(find.byIcon(LucideIcons.chevronLeft));
      await t.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.pumpAndSettle();
      expect(find.text('1 / 3'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(canvas, findsNothing);
    });
  }

  testWidgets('double tap anchors zoom; pan does not page; fit swipe resets image', (t) async {
    final files = [photo('one.png'), photo('two.png')];
    await open(t, files.first, files);
    final point = t.getCenter(canvas) + const Offset(40, -60);
    await doubleTap(t, point);
    final controller = transform(t);
    expect(controller.value.getMaxScaleOnAxis(), greaterThan(1));
    final local = point - t.getTopLeft(canvas);
    expect((controller.toScene(local) - local).distance, lessThan(.01));
    final before = controller.value.getTranslation().x;
    await t.drag(canvas, const Offset(-145, 0));
    await t.pumpAndSettle();
    expect(controller.value.getTranslation().x, lessThan(before));
    expect(find.text('one.png'), findsOneWidget);
    await doubleTap(t, point);
    expect(controller.value.isIdentity(), isTrue);
    await t.drag(canvas, const Offset(-145, 0));
    await t.pumpAndSettle();
    expect(find.text('two.png'), findsOneWidget);
    expect(transform(t).value.isIdentity(), isTrue);
    final shown = t.getRect(canvas);
    await t.tap(canvas);
    await t.pumpAndSettle(const Duration(milliseconds: 400));
    // Hidden chrome keeps its space, so the picture does not move, and it
    // takes no pointers or focus.
    expect(rail.hitTestable(), findsNothing);
    expect(find.byType(TRPaneHeader).hitTestable(), findsNothing);
    expect(t.getRect(canvas), shown);
    await t.tap(canvas);
    await t.pumpAndSettle(const Duration(milliseconds: 400));
    expect(find.text('two.png'), findsOneWidget);
  });

  testWidgets('pinch zooms without paging, rotate resets and zoom controls work', (t) async {
    final files = [photo('one.png'), photo('two.png')];
    await open(t, files.first, files);
    final center = t.getCenter(canvas);
    final a = await t.startGesture(center - const Offset(25, 0));
    final b = await t.startGesture(center + const Offset(25, 0));
    for (var i = 1; i <= 5; i++) {
      await a.moveBy(const Offset(-15, 0));
      await b.moveBy(const Offset(15, 0));
      await t.pump(const Duration(milliseconds: 40));
    }
    await a.up();
    await b.up();
    await t.pumpAndSettle();
    expect(find.text('one.png'), findsOneWidget);
    expect(transform(t).value.getMaxScaleOnAxis(), greaterThan(1));
    await command(t, 'Rotate');
    expect(transform(t).value.isIdentity(), isTrue);
    await command(t, 'Zoom in');
    await t.pumpAndSettle();
    expect(find.text('125%'), findsOneWidget);
    await t.tap(find.text('125%'));
    await t.pumpAndSettle();
    expect(transform(t).value.isIdentity(), isTrue);
  });

  testWidgets('late preview cannot replace the selected file', (t) async {
    final delayed = Completer<List<int>>();
    final files = [photo('one.png'), FileSource('slow.txt', () => delayed.future), photo('three.png')];
    await open(t, files.first, files);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump();
    expect(canvas, findsNothing);
    expect(find.text('slow.txt'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    delayed.complete(utf8.encode('late'));
    await t.pumpAndSettle();
    expect(find.text('three.png'), findsOneWidget);
    expect(canvas, findsOneWidget);
    expect(find.byType(TRCodeBlock), findsNothing);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('held drag tracks pixels, reverses and settles in a $width workspace', (t) async {
      final files = [photo('one.png'), photo('two.png'), photo('three.png')];
      await open(t, files[1], files, width: width);
      final rect = t.getRect(canvas);
      final toolbar = t.getRect(rail);
      final finger = await t.startGesture(rect.center);
      await finger.moveBy(const Offset(-100, 0));
      await t.pump();
      expect(t.getRect(canvas).left, closeTo(rect.left - 100, .01));
      expect(t.getRect(rail), toolbar);
      await t.pump(const Duration(milliseconds: 450));
      expect(t.getRect(canvas).left, closeTo(rect.left - 100, .01));
      await finger.moveBy(const Offset(150, 0));
      await t.pump();
      expect(t.getRect(canvas).left, closeTo(rect.left + 50, .01));
      await finger.up();
      await t.pumpAndSettle();
      expect(t.getRect(canvas), rect);
      expect(find.text('two.png'), findsOneWidget);
      final next = await t.startGesture(rect.center);
      await next.moveBy(Offset(-rect.width * .4, 0));
      await t.pump();
      await next.up();
      await t.pump();
      await t.pump();
      expect(t.getRect(canvas).left, closeTo(rect.left + rect.width * .6, .01));
      await t.pumpAndSettle();
      expect(find.text('three.png'), findsOneWidget);
      expect(t.getRect(canvas), rect);
    });
  }

  testWidgets('edge resistance, cancellation, fast flick and interruption', (t) async {
    final files = [photo('one.png'), photo('two.png')];
    await open(t, files.first, files);
    final finger = await t.startGesture(t.getCenter(canvas));
    await finger.moveBy(const Offset(140, 0));
    await t.pump();
    expect(t.getTopLeft(canvas).dx, inExclusiveRange(0, 140));
    await finger.moveBy(const Offset(-300, 0));
    await t.pump();
    await finger.cancel();
    await t.pumpAndSettle();
    expect(find.text('one.png'), findsOneWidget);
    await t.fling(canvas, const Offset(-85, 0), 1100);
    await t.pumpAndSettle();
    expect(find.text('two.png'), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronLeft));
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
    final x = t.getTopLeft(canvas).dx;
    expect(x, inExclusiveRange(-390, -30));
    final grab = await t.startGesture(const Offset(160, 400));
    await t.pump(const Duration(milliseconds: 400));
    expect(t.getTopLeft(canvas).dx, closeTo(x, .01));
    await grab.moveBy(const Offset(-40, 0));
    await t.pump();
    expect(t.getTopLeft(canvas).dx, closeTo(x - 40, .01));
    await grab.up();
    await t.pumpAndSettle();
    expect(find.text('two.png'), findsOneWidget);
  });

  testWidgets('only neighbouring derivatives are requested, never media or distant originals', (t) async {
    final reads = <int>[];
    final files = List.generate(
      7,
      (i) => FileSource(
        'image$i.png',
        () async => throw StateError('original'),
        thumbnail: () async {
          reads.add(i);
          return null;
        },
        size: 9000000,
      ),
    );
    files[3] = photo('selected.png');
    await open(t, files[3], files);
    expect(reads, [2, 4]);
  });

  Finder fileButton(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);
  final previous = fileButton('Previous file');
  final next = fileButton('Next file');
  testWidgets('compact mixed gallery keeps direct navigation, including errors and unsupported files', (
    t,
  ) async {
    final files = [
      FileSource.memory('notes.txt', utf8.encode('hello')),
      FileSource.memory('table.csv', utf8.encode('a,b\n1,2')),
      FileSource.memory('unknown.bin', Uint8List.fromList([0, 1])),
      FileSource('broken.txt', () async => throw StateError('broken')),
      photo('last.png'),
    ];
    await open(t, files.first, files, width: 320);
    expect(t.widget<TRIconButton>(previous).onPressed, isNull);
    for (final (i, file) in files.indexed) {
      expect(find.text(file.name), findsOneWidget);
      expect(find.text('${i + 1} / ${files.length}'), findsOneWidget);
      expect(find.byIcon(LucideIcons.galleryHorizontal), findsNothing);
      expect(find.byType(FileThumbnail), findsNothing);
      expect(previous.hitTestable(), findsOneWidget);
      expect(next.hitTestable(), findsOneWidget);
      if (i < files.length - 1) {
        await t.tap(next);
        await t.pumpAndSettle();
      }
    }
    expect(t.widget<TRIconButton>(next).onPressed, isNull);
    await t.tap(previous);
    await t.pumpAndSettle();
    expect(find.text('4 / 5'), findsOneWidget);
  });

  testWidgets('touch swipes page documents without stealing vertical or horizontal scrolling', (t) async {
    final files = [
      FileSource.memory('notes.txt', utf8.encode('line\n' * 150)),
      FileSource.memory('wide.csv', utf8.encode('a,b,c,d,e,f,g,h,i,j,k,l\n1,2,3,4,5,6,7,8,9,10,11,12')),
      photo('last.png'),
    ];
    await open(t, files.first, files);
    const center = Offset(195, 400);
    await t.dragFrom(center, const Offset(0, -175));
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    await t.dragFrom(center, const Offset(-180, 0));
    await t.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    final table = find.descendant(of: find.byType(TRTable), matching: find.byType(Scrollable)).first;
    await t.drag(table, const Offset(-170, 0));
    await t.pumpAndSettle();
    expect(t.state<ScrollableState>(table).position.pixels, greaterThan(0));
    expect(find.text('2 / 3'), findsOneWidget);
    await t.dragFrom(t.getCenter(find.byType(TRPaneHeader)), const Offset(-175, 0));
    await t.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    await t.drag(canvas, const Offset(175, 0));
    await t.pumpAndSettle();
    await t.dragFrom(center, const Offset(175, 0));
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
  });

  testWidgets('tapping hidden header or toolbar restores controls without activating them', (t) async {
    final files = [photo('one.png'), photo('two.png')];
    await open(t, files.first, files);
    final shown = t.getRect(canvas);
    for (final target in [rail, find.byType(TRPaneHeader)]) {
      final point = t.getCenter(target);
      await t.tap(canvas);
      await t.pumpAndSettle(const Duration(milliseconds: 400));
      expect(rail.hitTestable(), findsNothing);
      await t.tapAt(point);
      await t.pumpAndSettle(const Duration(milliseconds: 400));
      expect(rail.hitTestable(), findsOneWidget);
      expect(find.text('one.png'), findsOneWidget);
      expect(t.getRect(canvas), shown);
    }
  });

  testWidgets('compact info shows original image metadata and keeps primary actions visible', (t) async {
    var reads = 0;
    final bytes = await photo('original.png').read();
    // Native codecs complete outside the widget test's fake clock.
    await t.runAsync(() async {
      final stream = MemoryImage(bytes).resolve(ImageConfiguration.empty);
      final decoded = Completer<void>();
      final listener = ImageStreamListener((info, _) {
        info.dispose();
        decoded.complete();
      }, onError: decoded.completeError);
      stream.addListener(listener);
      await decoded.future;
      stream.removeListener(listener);
    });
    final file = FileSource('original.png', () async {
      reads++;
      return bytes;
    }, mime: 'image/png');
    await open(t, file, [file], width: 320);
    expect(previous, findsNothing);
    expect(next, findsNothing);
    expect(find.byIcon(mobileShare ? LucideIcons.share : LucideIcons.download), findsOneWidget);
    expect(find.byIcon(LucideIcons.externalLink), findsNothing);
    if (androidDownload) {
      await t.tap(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(TRMenu)));
      await t.pumpAndSettle();
      expect(find.text('Open in another app'), findsOneWidget);
      expect(find.text('Share'), findsOneWidget);
    }
    await showDetails(t);
    await t.pumpAndSettle();
    expect(find.byType(TRDrawer), findsOneWidget);
    expect(find.text('File information'), findsOneWidget);
    expect(find.text('PNG · image/png'), findsOneWidget);
    expect(find.text(byteLabel(bytes.length)), findsOneWidget);
    expect(find.text('1 × 1 px'), findsOneWidget);
    expect(find.text('Open in another app'), androidDownload ? findsNothing : findsOneWidget);
    expect(reads, 1);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(TRDrawer), findsNothing);
    expect(canvas, findsOneWidget);
  });

  testWidgets('info works without a preview or export capability', (t) async {
    final file = FileSource(
      'report.txt',
      () async => throw StateError('private'),
      size: 999,
      canExport: false,
    );
    await open(t, file, [file]);
    expect(find.byIcon(mobileShare ? LucideIcons.share : LucideIcons.download), findsNothing);
    await showDetails(t);
    await t.pumpAndSettle();
    expect(find.text('999 B'), findsOneWidget);
    expect(find.text('Open in another app'), findsNothing);
    expect(find.textContaining('private'), findsNothing);
  });
}
