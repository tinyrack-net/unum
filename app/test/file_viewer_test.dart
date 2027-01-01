import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/documents.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/renderers.dart';
import 'package:unum_app/src/files/text_blocks.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/files/viewer_find.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  testWidgets('short touch landscape gives the file the full workspace, not a second pane', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(844, 390);
    addTearDown(t.view.reset);
    final file = FileSource.memory('report.csv', utf8.encode('name,id\nrow,1'));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.android),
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
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(find.byType(TRTable), findsOneWidget);
    expect(find.byType(TRSplitView), findsNothing);
    expect(find.text('open'), findsNothing);
    t.view.physicalSize = const Size(1024, 768);
    await t.pumpAndSettle();
    expect(find.byType(TRSplitView), findsOneWidget);
    expect(find.byType(TRTable), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets('HTML without scripts still offers Run and asks for consent', (t) async {
    final preview = await loadPreview(FileSource.memory('demo.html', utf8.encode('<p>Static</p>')));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: PreviewBody(preview: preview)),
      ),
    );
    await t.pumpAndSettle(const Duration(seconds: 3));
    await t.tap(find.byIcon(LucideIcons.play));
    await t.pumpAndSettle();
    expect(find.text('Run JavaScript in this file?'), findsOneWidget);
    expect(find.byIcon(LucideIcons.square), findsNothing);
  });
  testWidgets('HTML playback lives in the viewer rail and requires explicit consent', (t) async {
    final preview = await loadPreview(FileSource.memory('demo.html', utf8.encode('<script>go()</script>')));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: PreviewBody(preview: preview)),
      ),
    );
    await t.pumpAndSettle(const Duration(seconds: 3));
    final play = find.descendant(of: find.byType(TRViewerToolbar), matching: find.byIcon(LucideIcons.play));
    expect(play, findsOneWidget);
    expect(find.text('Run JavaScript'), findsNothing);
    await t.tap(play);
    await t.pumpAndSettle();
    expect(find.text('Run JavaScript in this file?'), findsOneWidget);
    await t.tap(find.text('Run JavaScript'));
    await t.pumpAndSettle(const Duration(seconds: 3));
    expect(find.byIcon(LucideIcons.square), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.square));
    await t.pumpAndSettle(const Duration(seconds: 3));
    expect(play, findsOneWidget);
  });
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
  test('large text stays complete through 5 MiB, including multibyte UTF-8', () async {
    final bytes = utf8.encode('x' * (maxTextBytes - 6) + '한글');
    final p = await loadPreview(FileSource.memory('large.json', bytes));
    expect(p.kind, FileKind.text);
    expect(p.truncated, isFalse);
    expect(p.original, same(bytes));
    expect(p.text!.endsWith('한글'), isTrue);
    for (final n in [maxRichBytes, maxRichBytes + 1]) {
      final rich = await loadPreview(FileSource.memory('a.json', utf8.encode('1' * n)));
      expect(rich.kind, n == maxRichBytes ? FileKind.json : FileKind.text);
    }
  });
  test('oversized text skips reads and never exports a probe', () async {
    for (final ext in ['JSON', 'jsonl', 'csv', 'md', 'dart', 'txt', 'log', 'svg', 'html']) {
      final file = FileSource(
        'a.$ext',
        () async => fail('full read'),
        size: (ext == 'html' ? maxHtmlBytes : maxTextBytes) + 1,
        prefix: (_) async => fail('probe'),
      );
      final p = await loadPreview(file);
      expect(p.unavailable, PreviewUnavailable.tooLarge);
      expect(p.original, isNull);
    }
    final file = FileSource(
      'a.json',
      () async => [42],
      prefix: (end) async {
        expect(end, maxTextBytes);
        return http.Response.bytes(Uint8List(end + 1)..fillRange(0, 512, 65), 206);
      },
    );
    final p = await loadPreview(file);
    expect(p.unavailable, PreviewUnavailable.tooLarge);
    expect(p.original, isNull);
    expect(await file.read(), [42]);
  });
  test('blocks bound long lines and group tiny lines without splitting UTF-16 pairs', () {
    final source = '${'x' * 4095}😀${'y' * 70000}';
    final b = TextBlocks(source);
    expect(b.simple, isFalse);
    expect(b.text(1).startsWith('😀'), isTrue);
    expect(List.generate(b.starts.length, b.text).join(), source);
    expect(b.lines, everyElement(1));
    final blank = TextBlocks('\n' * 100000);
    expect(blank.starts.length, lessThan(1600));
    expect(blank.lines.last, 100001);
    expect(List.generate(blank.starts.length, blank.text).join('\n'), '\n' * 100000);
  });
  test('JSON limits nesting and formatted output, not quoted brackets', () {
    final quoted = jsonEncode('"[' * 100);
    expect(prettyJson(quoted, false), quoted);
    expect(() => prettyJson('[' * 65 + ']' * 65, false), throwsFormatException);
    expect(() => prettyJson("${'[' * 60}${'0,' * 10000}0${']' * 60}", false), throwsFormatException);
  });
  test('large files without a renderer are unsupported, not too large', () async {
    const mib = 1024 * 1024;
    final blend = Uint8List(3 * mib)..setAll(0, utf8.encode('OPAQUE-file'));
    final unknown = await loadPreview(FileSource.memory('scene.opaque', blend));
    expect(unknown.kind, FileKind.unknown);
    expect(unknown.unavailable, PreviewUnavailable.unsupported);
    final pdf = Uint8List(33 * mib)..setAll(0, utf8.encode('%PDF-1.4'));
    final large = await loadPreview(FileSource.memory('large.pdf', pdf));
    expect(large.kind, FileKind.unknown);
    expect(large.unavailable, PreviewUnavailable.tooLarge);
    final small = await loadPreview(FileSource.memory('scene.opaque', Uint8List(16)));
    expect(small.unavailable, PreviewUnavailable.unsupported);
  });
  for (final (name, size, tooLarge) in [
    ('scene.opaque', 3 * 1024 * 1024, false),
    ('large.json', maxTextBytes + 1, true),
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
  for (final dark in [false, true]) {
    testWidgets('standalone viewer inherits Material typography (dark: $dark)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TRButton(
                onPressed: () =>
                    viewFile(context, FileSource('large.json', () async => [], size: maxTextBytes + 1)),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final message = find.text(lookupAppLocalizations(const Locale('en')).viewerLarge);
      final context = tester.element(message);
      final style = DefaultTextStyle.of(context).style;
      expect(style.color, Theme.of(context).textTheme.bodyMedium!.color);
      expect(style.decoration, isNot(TextDecoration.underline));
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
    testWidgets('archive rows and background fill the preview at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final archive = Archive()..addFile(ArchiveFile.string('folder/test.txt', 'hello'));
      final preview = await loadPreview(
        FileSource.memory('test.zip', Uint8List.fromList(ZipEncoder().encode(archive))),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(body: PreviewBody(preview: preview)),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byType(ListView);
      final bounds = tester.getRect(list);
      final row = tester.getRect(find.byType(TRNavigationRow));
      expect(bounds.topLeft, Offset.zero);
      expect(bounds.width, width);
      expect(bounds.bottom, tester.getTopLeft(find.byType(TRViewerToolbar)).dy);
      expect(row.topLeft, bounds.topLeft);
      expect(row.width, bounds.width);
      expect(find.ancestor(of: list, matching: find.byType(TRSurface)), findsWidgets);
    });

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
