import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/pdf_thumbnails.dart';
import 'package:unum_app/src/files/players.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/files/viewer_controls.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';

// A document longer than both viewports. Alternate page proportions and
// use real PDF text so we exercise pdfrx's native renderer and search.
String _pdf(int count) {
  final body = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  void add(String entry) {
    offsets.add(body.length);
    body.writeln('${offsets.length} 0 obj\n$entry\nendobj');
  }

  add('<< /Type /Catalog /Pages 2 0 R >>');
  final kids = List.generate(count, (i) => '${4 + i * 2} 0 R').join(' ');
  add('<< /Type /Pages /Kids [$kids] /Count $count >>');
  add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  for (var i = 0; i < count; i++) {
    final width = i.isEven ? 400 : 520;
    add(
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $width 720] /Resources << /Font << /F1 3 0 R >> >> /Contents ${5 + i * 2} 0 R >>',
    );
    final text = 'BT /F1 36 Tf 25 620 Td (Page ${i + 1}) Tj ET';
    add('<< /Length ${text.length} >>\nstream\n$text\nendstream');
  }
  final start = body.length;
  final size = offsets.length + 1;
  body.writeln('xref\n0 $size\n0000000000 65535 f ');
  for (final offset in offsets) {
    body.writeln('${offset.toString().padLeft(10, '0')} 00000 n ');
  }
  body.writeln('trailer\n<< /Root 1 0 R /Size $size >>\nstartxref\n$start\n%%EOF');
  return body.toString();
}

Future<void> _until(WidgetTester t, bool Function() ready) async {
  for (var i = 0; i < 150 && !ready(); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 100));
  }
  expect(ready(), isTrue);
}

void main() {
  for (final width in [320.0, 1024.0]) {
    testWidgets('PDF thumbnails are lazy, bounded and track navigation at $width', (t) async {
      Pdfrx.cacheDirectoryPath = Directory.systemTemp.path;
      t.view.devicePixelRatio = 4;
      t.view.physicalSize = Size(width, 720) * 4;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final file = await loadPreview(FileSource.memory('demo.pdf', utf8.encode(_pdf(50))));
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: width < 600 ? TinyrackTheme.light() : TinyrackTheme.dark(),
          home: Scaffold(
            body: PdfBody(
              file,
              chrome: ViewerChrome(gallery: ViewerGallery(0, 3, (_) {}, toggleFilmstrip: () {})),
            ),
          ),
        ),
      );
      final rail = find.byType(TRViewerToolbar);
      final ready = find.descendant(of: rail, matching: find.text('1 / 50'));
      Future<void> command(String label) async {
        final button = find.descendant(
          of: rail,
          matching: find.byWidgetPredicate((w) => w is TRIconButton && w.label == label),
        );
        if (button.evaluate().isEmpty) {
          await t.tap(find.descendant(of: rail, matching: find.byIcon(LucideIcons.ellipsis)));
          await t.pump();
          await t.pump(const Duration(milliseconds: 300));
          await t.tap(find.text(label).last);
        } else {
          await t.tap(button);
        }
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
      }

      final tiles = find.byType(PdfPageView, skipOffstage: false);
      final thumbs = find.byType(PdfThumbnails);
      final viewer = find.byType(PdfViewer);
      // The rail is drawn before the document opens; nothing in it moves.
      final before = t.getRect(rail);
      await _until(t, () => ready.evaluate().isNotEmpty);
      expect(t.getRect(rail), before);
      final controller = t.widget<PdfViewer>(viewer).controller!;
      expect(tiles, findsNothing);
      await command('Page thumbnails');
      final images = find.descendant(of: thumbs, matching: find.byType(RawImage));
      await _until(t, () => images.evaluate().isNotEmpty);
      expect(tiles.evaluate().length, lessThan(10));
      for (final image in t.widgetList<RawImage>(images)) {
        expect(image.image!.width, lessThanOrEqualTo(256));
        expect(image.image!.height, lessThanOrEqualTo(256));
      }
      expect(t.widget<PdfThumbnails>(thumbs).document, same(controller.document));
      if (width < 600) {
        expect(t.getRect(thumbs).top, t.getRect(viewer).bottom);
      } else {
        expect(t.getRect(thumbs).right, t.getRect(viewer).left);
      }
      await t.tap(find.text('2'));
      await _until(t, () => controller.pageNumber == 2 && find.text('2 / 50').evaluate().isNotEmpty);
      expect(t.widget<PdfThumbnails>(thumbs).page, 2);
      final pageBounds = t.getRect(viewer);
      expect(find.text('2 / 50').hitTestable(), findsOneWidget);
      await t.tap(find.text('2 / 50'));
      await t.pump();
      expect(t.getRect(viewer), pageBounds);
      await t.enterText(find.byType(EditableText), '48');
      await t.testTextInput.receiveAction(TextInputAction.go);
      await t.pump();
      await _until(
        t,
        () => controller.pageNumber == 48 && find.text('48').hitTestable().evaluate().isNotEmpty,
      );
      expect(find.text('1'), findsNothing);
      expect(t.widget<PdfThumbnails>(thumbs).page, 48);
      final pages = t.getRect(viewer);
      await command('Search in file');
      // The find bar floats over the page; thumbnails and page stay put.
      expect(t.getRect(viewer), pages);
      expect(thumbs, findsOneWidget);
      await t.enterText(find.byType(EditableText), 'Page 20');
      await _until(t, () => controller.pageNumber == 20);
      await t.tap(find.descendant(of: find.byType(ViewerFindBar), matching: find.byIcon(LucideIcons.x)));
      await t.pump();
      await _until(t, () => find.text('20').hitTestable().evaluate().isNotEmpty);
      expect(t.widget<PdfThumbnails>(thumbs).page, 20);
      await command('Page thumbnails');
      expect(tiles, findsNothing);
      final labels = t.widgetList<TRIconButton>(
        find.descendant(of: rail, matching: find.byType(TRIconButton)),
      );
      expect(labels.map((b) => b.label), contains('Next file'));
      await command('Next page');
      await _until(t, () => controller.pageNumber == 21);
      expect(t.getRect(rail), before);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 1));
    });
  }
}
