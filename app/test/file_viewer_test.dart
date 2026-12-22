import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/documents.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  test('sniff before extension; playlists cannot open as media', () async {
    expect(identify(utf8.encode('%PDF-1.4'), 'txt'), FileKind.pdf);
    expect(identify(utf8.encode('PK\x03\x04'), 'xlsx'), FileKind.unknown);
    expect(identify(utf8.encode('#EXTM3U\nhttps://example.org'), 'mp4'), FileKind.text);
    expect(identify(utf8.encode('RIFF1234WAVE'), 'wav'), FileKind.audio);
    expect(identify(utf8.encode('0000ftypmp42'), 'mp4'), FileKind.video);
    expect(identify(utf8.encode('GIF89a'), 'jpg'), FileKind.image);
    expect(identify(utf8.encode('print(1)'), 'py'), FileKind.code);
    expect((await loadPreview(FileSource.memory('a.txt', Uint8List.fromList([255])))).kind, FileKind.unknown);
    expect(canHandOff('report.PSD'), isTrue);
    for (final name in [
      'test.ps1',
      'a.exe',
      'foo.lnk',
      '../x.pdf',
      r'C:\x.pdf',
      'x.pdf.cmd',
      'y.desktop',
      'a.html',
    ]) {
      expect(canHandOff(name), isFalse);
    }
  });
  test('partial text is not parsed or exported as the original', () async {
    final bytes = utf8.encode('x' * (2 * 1024 * 1024 - 1) + '한글');
    final p = await loadPreview(FileSource.memory('large.json', bytes));
    expect(p.kind, FileKind.text);
    expect(p.truncated, isTrue);
    expect(p.original, isNull);
    expect(p.text!.endsWith('x'), isTrue);
    expect(await p.file.read(), same(bytes));
  });
  test('large files without a renderer are unsupported, not too large', () async {
    const mib = 1024 * 1024;
    final blend = Uint8List(3 * mib)..setAll(0, utf8.encode('BLENDER-v300'));
    final unknown = await loadPreview(FileSource.memory('scene.blend', blend));
    expect(unknown.kind, FileKind.unknown);
    expect(unknown.unavailable, PreviewUnavailable.unsupported);
    final pdf = Uint8List(33 * mib)..setAll(0, utf8.encode('%PDF-1.4'));
    final large = await loadPreview(FileSource.memory('large.pdf', pdf));
    expect(large.kind, FileKind.unknown);
    expect(large.unavailable, PreviewUnavailable.tooLarge);
    final small = await loadPreview(FileSource.memory('scene.blend', Uint8List(16)));
    expect(small.unavailable, PreviewUnavailable.unsupported);
  });
  for (final (name, size, tooLarge) in [
    ('scene.blend', 3 * 1024 * 1024, false),
    ('large.pdf', 33 * 1024 * 1024, true),
  ]) {
    testWidgets('viewer explains why $name cannot be previewed', (tester) async {
      final data = Uint8List(size)..setAll(0, utf8.encode(name.endsWith('.pdf') ? '%PDF-1.4' : 'BLENDER'));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: FileWorkspace(
              child: Builder(
                builder: (c) => Center(
                  child: TRButton(
                    onPressed: () => viewFile(c, FileSource.memory(name, data)),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      final l = lookupAppLocalizations(const Locale('en'));
      expect(find.text(tooLarge ? l.viewerLarge : l.viewerUnsupported), findsOneWidget);
      expect(find.text(tooLarge ? l.viewerUnsupported : l.viewerLarge), findsNothing);
    });
  }
  test('HTML and SVG are inert', () {
    expect(
      htmlBlocks('<h1>Hi</h1><script>bad()</script><p>OK<img src="https://example.org"></p>')
          .map((e) => e.text),
      ['Hi', 'OK'],
    );
    expect(passiveSvg('<svg><path d="M0 0"/></svg>'), isTrue);
    for (final svg in [
      '<svg onload="bad()"/>',
      '<svg><image href="a"/></svg>',
      '<svg><use href="#b"/></svg>',
      '<!DOCTYPE svg><svg/>',
    ]) {
      expect(passiveSvg(svg), isFalse);
    }
  });
  test('tables and JSON preserve data', () {
    expect(tableRows('a,b\n001,"x,y"', 'csv').last, ['001', 'x,y']);
    expect(tableRows('a\tb\n1\t2', 'tsv').last, ['1', '2']);
    expect(jsonDecode(prettyJson('1\n2', true)), [1, 2]);
    expect(() => prettyJson('{', false), throwsFormatException);
  });
  test('zip, tar and gzip listings do not extract files', () {
    final archive = Archive()..addFile(ArchiveFile.string('folder/test', 'Hello'));
    final tar = TarEncoder().encode(archive);
    for (final data in [ZipEncoder().encode(archive), tar, GZipEncoder().encode(tar)]) {
      expect(archiveEntries(Uint8List.fromList(data), 'a').single, (name: 'folder/test', size: 5));
    }
    expect(archiveEntries(Uint8List.fromList(GZipEncoder().encode(utf8.encode('test'))), 'data.gz').single, (
      name: 'data',
      size: 4,
    ));
  });
  for (final width in [320.0, 390.0, 1280.0]) {
    testWidgets('open, switch source and close at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final prefix = width == 320 ? '긴파일명-without-spaces-' * 10 : '';
      final file = FileSource.memory('${prefix}report.csv', utf8.encode('name,id\n${prefix}row,1'));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: FileWorkspace(
              child: Builder(
                builder: (c) => Center(
                  child: TRButton(onPressed: () => viewFile(c, file), child: const Text('open')),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(TRTable), findsOneWidget);
      expect(find.text('1 row · 2 columns'), findsOneWidget);
      expect(find.byIcon(LucideIcons.chevronRight), findsNothing);
      final rail = find.byType(TRViewerToolbar);
      Future<void> command(String label, IconData icon) async {
        if (width < 600) {
          await tester.tap(find.descendant(of: rail, matching: find.byIcon(LucideIcons.ellipsis)));
          await tester.pumpAndSettle();
          await tester.tap(find.text(label).last);
        } else {
          await tester.tap(find.descendant(of: rail, matching: find.byIcon(icon)));
        }
        await tester.pumpAndSettle();
      }

      await command('Search in file', LucideIcons.search);
      await tester.enterText(
        find.descendant(of: find.byType(TRTextField), matching: find.byType(EditableText)),
        'absent',
      );
      await tester.pumpAndSettle();
      expect(find.text('No matching lines'), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(ViewerFindBar), matching: find.byIcon(LucideIcons.x)));
      await tester.pumpAndSettle();
      expect(find.byType(TRSplitView), width > 840 ? findsOneWidget : findsNothing);
      await command('Source', LucideIcons.codeXml);
      expect(find.byType(TRCodeBlock), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('open'), findsOneWidget);
      expect(find.byType(TRCodeBlock), findsNothing);
    });
  }
}
