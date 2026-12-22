import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/files/thumbnail.dart';

Widget _tile(FileSource source) => SizedBox(
  width: 120,
  height: 84,
  child: FileThumbnail(source: source, fallback: const Text('fallback')),
);

Widget _app(Widget child) => MaterialApp(
  theme: TinyrackTheme.light(),
  home: Center(child: child),
);

FileSource _text(String name, String text) => FileSource.memory(name, utf8.encode(text));

Future<void> _show(WidgetTester tester, FileSource source) async {
  await tester.pumpWidget(_app(_tile(source)));
  await tester.pumpAndSettle();
  expect(tester.getSize(find.byType(FileThumbnail)), const Size(120, 84));
}

void main() {
  testWidgets('only read on paint, reuse a mounted source, replace by identity', (tester) async {
    var reads = 0;
    final file = FileSource('a.txt', () async {
      reads++;
      return utf8.encode('one');
    }, size: 3);
    await tester.pumpWidget(_app(Offstage(child: _tile(file))));
    expect(reads, 0);
    await _show(tester, file);
    await _show(tester, file);
    expect(reads, 1);
    expect(find.textContaining('one', findRichText: true), findsOneWidget);
    await _show(tester, _text('a.txt', 'two'));
    expect(find.textContaining('one', findRichText: true), findsNothing);
    expect(find.textContaining('two', findRichText: true), findsOneWidget);
  });

  testWidgets('limit parallel reads and discard removed work', (tester) async {
    var reads = 0;
    final pending = Completer<List<int>>();
    await tester.pumpWidget(
      _app(
        Wrap(
          children: [
            for (var i = 0; i < 12; i++)
              _tile(
                FileSource('a$i', () {
                  reads++;
                  return pending.future;
                }, size: 3),
              ),
          ],
        ),
      ),
    );
    expect(reads, 3);
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    pending.complete(utf8.encode('abc'));
    await tester.pumpAndSettle();
    expect(reads, 3);
  });

  testWidgets('single range probe for long text and oversized binary; no unbounded reads', (tester) async {
    var reads = 0, probes = 0;
    FileSource source(String start, {bool ranges = true, String name = 'file'}) => FileSource(
      name,
      () async {
        reads++;
        return [];
      },
      size: 100000000,
      prefix: ranges
          ? (end) async {
              probes++;
              expect(end, 4096);
              return http.Response.bytes(utf8.encode('${start.padRight(end, 'a')}한'), 206);
            }
          : null,
    );
    await _show(tester, source('hello', name: 'large.json'));
    expect(find.text('fallback'), findsOneWidget);
    expect(probes, 0);
    await _show(tester, source('hello'));
    expect(find.textContaining('hello', findRichText: true), findsOneWidget);
    await _show(tester, source('%PDF-1.5'));
    expect(find.text('fallback'), findsOneWidget);
    await _show(tester, source('hello', ranges: false));
    expect(find.text('fallback'), findsOneWidget);
    expect(reads, 0);
    expect(probes, 2);
  });

  testWidgets('plain text, syntax, markup and tables render actual inert content', (tester) async {
    for (final (ext, text, visible) in [
      ('txt', '한글', '한글'),
      ('dart', 'final x = 123;', 'final x = 123;'),
      ('json', '{"abc":1}', '"abc": 1'),
      ('md', '# Title\n\n[visit](https://example.org)', 'Title'),
      ('html', '<script>bad()</script><h1>Hello</h1><img src="https://example.org">', 'Hello'),
      ('csv', 'name,id\nApple,12', 'Apple'),
      ('tsv', 'name\tid\nPear\t3', 'Pear'),
    ]) {
      await _show(tester, _text('outer.$ext', text));
      expect(find.textContaining(visible, findRichText: true), findsOneWidget, reason: ext);
      for (final hidden in ['outer.', 'bad()', 'example.org', 'fallback']) {
        expect(find.textContaining(hidden, findRichText: true), findsNothing);
      }
    }
  });

  testWidgets('list directory entries, never member contents', (tester) async {
    final archive = Archive()..addFile(ArchiveFile.string('folder/test', 'private'));
    final tar = TarEncoder().encode(archive);
    for (final bytes in [ZipEncoder().encode(archive), tar, GZipEncoder().encode(tar)]) {
      await _show(tester, FileSource.memory('outer', Uint8List.fromList(bytes)));
      expect(find.textContaining('folder/test', findRichText: true), findsOneWidget);
      expect(find.textContaining('private', findRichText: true), findsNothing);
    }
  });

  testWidgets('unsafe, malformed, unreadable and unsupported inputs stay on fallback', (tester) async {
    for (final file in [
      _text('file.svg', '<svg><image href="https://example.org"/></svg>'),
      _text('file.svg', '<svg onload="bad()"/>'),
      _text('file.txt', 'abc\x00def'),
      _text('file.mp4', '0000ftypmp42'),
      FileSource.memory('file.txt', Uint8List.fromList([255])),
      FileSource('private.txt', () async => throw StateError('private'), size: 3),
    ]) {
      await _show(tester, file);
      expect(find.text('fallback'), findsOneWidget);
    }
  });
}
