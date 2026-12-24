import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:csv/csv.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:xml/xml.dart';

import 'preview.dart';

/// Inert document projection. No WebView, resource resolver, CSS, form or
/// link actions. Keep semantic blocks instead of evaluating author markup.
List<({String tag, String text})> htmlBlocks(String source) {
  final body = html.parse(source).body!;
  for (final hidden in body.querySelectorAll(
    'script,style,template,iframe,object,embed,svg,canvas,link,meta,noscript',
  )) {
    hidden.remove();
  }
  final result = <({String tag, String text})>[];
  void visit(dom.Node node, int depth) {
    if (depth > maxHtmlDepth || result.length > maxHtmlNodes) throw const FormatException();
    final tag = node is dom.Element ? node.localName ?? '' : 'text';
    if (const {
      'body',
      'div',
      'article',
      'main',
      'section',
      'header',
      'footer',
      'ul',
      'ol',
      'table',
      'tbody',
      'thead',
      'aside',
      'nav',
    }.contains(tag)) {
      for (final child in node.nodes) {
        visit(child, depth + 1);
      }
    } else if (node is dom.Text || node is dom.Element) {
      final value = tag == 'tr' ? node.nodes.map((n) => n.text).join('  ·  ') : node.text ?? '';
      if (value.trim().isNotEmpty) result.add((tag: tag, text: value.trim()));
    }
  }

  visit(body, 0);
  return result;
}

/// Permit only passive vector primitives. Reject external references, entity
/// declarations, styles, embedded images, filters and recursive use chains.
bool passiveSvg(String source) {
  if (source.length > 512 * 1024 ||
      source.contains('<!') ||
      source.contains('<?', source.startsWith('<?xml ') ? 5 : 0)) {
    return false;
  }
  final doc = XmlDocument.parse(source);
  if (doc.rootElement.name.local != 'svg') return false;
  const tags = {
    'svg',
    'title',
    'desc',
    'g',
    'path',
    'rect',
    'circle',
    'ellipse',
    'line',
    'polygon',
    'polyline',
    'text',
    'tspan',
    'defs',
    'linearGradient',
    'radialGradient',
    'stop',
    'clipPath',
  };
  var count = 0;
  for (final node in doc.descendants.whereType<XmlElement>()) {
    if (++count > 10000 || !tags.contains(node.name.local) || node.ancestors.take(65).length > 64) {
      return false;
    }
    for (final a in node.attributes) {
      final key = a.name.local.toLowerCase();
      final v = a.value.toLowerCase();
      if (key.startsWith('on') ||
          key == 'href' ||
          key == 'style' ||
          v.contains('url') && !RegExp(r'^url\(#[a-z0-9_-]+\)$').hasMatch(v)) {
        return false;
      }
    }
  }
  return true;
}

// Limit nesting before decoding, then stop indentation as soon as its output
// budget is spent. Quoted brackets and escaped quotes are data, not nesting.
String prettyJson(String source, bool lines) {
  var depth = 0;
  var quoted = false;
  for (var i = 0; i < source.length; i++) {
    final c = source.codeUnitAt(i);
    if (quoted && c == 92) {
      i++;
    } else if (c == 34) {
      quoted = !quoted;
    } else if (!quoted) {
      if (c == 91 || c == 123) depth++;
      if (c == 93 || c == 125) depth--;
      if (depth > 64 || depth < 0) throw const FormatException();
    }
  }
  final json = lines
      ? const LineSplitter().convert(source).where((s) => s.trim().isNotEmpty).map(jsonDecode).toList()
      : jsonDecode(source);
  final output = _FormattedJson();
  const JsonEncoder.withIndent('  ').startChunkedConversion(output).add(json);
  return output.buffer.toString();
}

class _FormattedJson implements Sink<String> {
  final buffer = StringBuffer();
  @override
  void add(String chunk) {
    if (buffer.length + chunk.length > 1024 * 1024) throw const FormatException();
    buffer.write(chunk);
  }

  @override
  void close() {}
}

List<List<String>> tableRows(String source, String ext) {
  final rows = Csv(fieldDelimiter: ext == 'tsv' ? '\t' : ',', autoDetect: false).decode(source);
  if (rows.isEmpty ||
      rows.length > 10001 ||
      rows.any((r) => r.length > 128 || r.any((cell) => cell.toString().length > 4096))) {
    throw const FormatException();
  }
  return [
    for (final row in rows) [for (final cell in row) cell.toString()],
  ];
}

typedef Entry = ({String name, int size});
List<Entry> archiveEntries(Uint8List bytes, String name) {
  final entries = <Entry>[];
  void add(String name, int size) {
    if (entries.length >= 10000 || name.length > 4096) throw const FormatException();
    entries.add((name: name, size: size));
  }

  if (bytes[0] == 0x50) {
    for (final header in ZipDirectory().headers(InputMemoryStream(bytes), files: false)) {
      add(header.filename, header.uncompressedSize);
    }
  } else {
    final gzip = bytes[0] == 0x1f;
    final data = gzip
        ? GZipDecoder().decodeBytes(bytes, maxOutputSize: 16 * 1024 * 1024, throwOnError: true)
        : bytes;
    if (gzip && (data.length < 262 || ascii.decode(data.sublist(257, 262), allowInvalid: true) != 'ustar')) {
      add(name.replaceFirst(RegExp(r'\.gz$', caseSensitive: false), ''), data.length);
    } else {
      TarDecoder().decodeBytes(
        data,
        // Keep a lazy slice only until the callback: noData loses the size.
        storeData: true,
        keepEntries: false,
        throwOnError: true,
        callback: (file) => add(file.name, file.size),
      );
    }
  }
  return entries;
}
