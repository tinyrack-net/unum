import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html;
import 'package:unum_app/src/files/static_html.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/source.dart';

void main() {
  test('only fragment links survive and resolve inside the isolated document', () {
    final doc = html.parse(
      staticHtml('''<base href="https://invalid.test/"><a href="#phone" target="_top">Mobile</a>
      <article id="phone"></article><a href="//invalid.test/#x">Remote</a><a href="next">Next</a>'''),
    );
    expect(doc.querySelectorAll('base').single.attributes['href'], 'about:srcdoc');
    final link = doc.querySelectorAll('a[href]').single;
    expect(link.attributes['href'], '#phone');
    expect(link.attributes['target'], isNull);
    expect(doc.querySelector('#phone'), isNotNull);
  });
  test('HTML accepts 32 MiB while automatic previews stop at 2 MiB', () async {
    expect(maxHtmlThumbnailBytes, 2 * 1024 * 1024);
    const size = 32 * 1024 * 1024;
    final data = Uint8List(size)..fillRange(0, size, 65);
    final head = utf8.encode('<script>let data="');
    final tail = utf8.encode('";</script><p>한글</p>');
    data.setAll(0, head);
    data.setAll(size - tail.length, tail);
    final preview = await loadPreview(FileSource.memory('page.HTM', data));
    expect(preview.kind, FileKind.html);
    final prepared = staticHtml(preview.text!);
    expect(prepared, contains('<p>한글</p>'));
    expect(prepared, isNot(contains('<script>')));
  });
  test('expanded HTML structure budget preserves nested content', () {
    expect(staticHtml('${'<div>' * 100}${'<p>x</p>' * 9000}'), contains('<p>x</p>'));
  });
  test('static HTML retains responsive CSS, passive SVG and disclosures', () async {
    const source = '''<style>@media(max-width:480px){.node{display:grid}}</style>
      <main class="node" style="color:red"><svg viewBox="0 0 100 40">
      <path d="M0 0h50"/><text x="12">한글 &amp; English</text></svg></main>
      <details open><summary>More</summary>OK</details>''';
    final file = FileSource.memory('flow.HTM', utf8.encode(source));
    final preview = await loadPreview(file);
    expect(preview.kind, FileKind.html);
    final doc = html.parse(staticHtml(preview.text!));
    expect(doc.querySelector('main.node')!.attributes['style'], 'color:red');
    expect(doc.querySelector('svg')!.attributes['viewBox'], '0 0 100 40');
    expect(doc.querySelector('svg text')!.text, '한글 & English');
    expect(doc.querySelector('details[open] summary')!.text, 'More');
    expect(doc.head!.text, contains('@media'));
    expect(utf8.decode(await file.read()), source);
  });
  test('reparsed output has no navigation, active content or resource attributes', () {
    final doc = html.parse(
      staticHtml('''<base href="https://invalid.test/"><meta http-equiv=refresh content="0;url=bad">
    <script>bad()</script><link rel=prefetch href="bad"><iframe srcdoc="bad"></iframe>
    <img src="file:///test" onerror="bad()" srcset="bad"><img src="data:image/png;base64,QQ==">
    <a href="javascript:bad()" ping="bad">OK</a><form><input autofocus></form>
    <div title='&quot; onclick=&quot;bad()'>&lt;script&gt;</div>
    <svg onload="bad()"><use href="bad"/><animate/><foreignObject><iframe></iframe></foreignObject></svg>'''),
    );
    expect(
      doc.querySelectorAll(
        'script,link,iframe,form,input,use,animate,foreignObject,[onload],[onerror],[onclick],body [href],[srcset],[ping]',
      ),
      isEmpty,
    );
    expect(doc.querySelectorAll('[src]').single.attributes['src'], 'data:image/png;base64,QQ==');
    expect(
      doc.querySelectorAll('meta[http-equiv]').single.attributes['content'],
      contains("default-src 'none'"),
    );
    expect(doc.querySelector('div')!.text, '<script>');
  });
  test('limits malformed or oversized documents before display', () {
    for (final input in [
      '<div>' * (maxHtmlDepth + 1),
      '<br>' * (maxHtmlNodes + 1),
      'a' * (maxHtmlBytes + 1),
    ]) {
      expect(() => staticHtml(input), throwsFormatException);
    }
  });
}
