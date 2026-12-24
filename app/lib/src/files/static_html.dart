import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

import 'preview.dart';

// Rebuild, never splice untrusted markup into a privileged document. The
// result still requires an empty-sandbox srcdoc. CSP covers CSS resources
// (including escaped URLs, @import and image-set); no resource loader/API.
const _tags = {
  'main',
  'section',
  'article',
  'header',
  'footer',
  'aside',
  'nav',
  'figure',
  'figcaption',
  'div',
  'p',
  'span',
  'br',
  'hr',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'blockquote',
  'pre',
  'code',
  'ol',
  'ul',
  'li',
  'dl',
  'dt',
  'dd',
  'b',
  'i',
  'u',
  's',
  'small',
  'em',
  'strong',
  'mark',
  'sub',
  'sup',
  'kbd',
  'samp',
  'time',
  'abbr',
  'a',
  'table',
  'caption',
  'thead',
  'tbody',
  'tfoot',
  'tr',
  'td',
  'th',
  'colgroup',
  'col',
  'details',
  'summary',
  'progress',
  'meter',
  'button',
  'label',
  'img',
  'svg',
  'g',
  'rect',
  'circle',
  'ellipse',
  'line',
  'path',
  'polyline',
  'polygon',
  'text',
  'tspan',
  'defs',
  'linearGradient',
  'radialGradient',
  'stop',
  'clipPath',
  'marker',
  'desc',
};
const _attrs = {
  'class',
  'id',
  'style',
  'title',
  'lang',
  'dir',
  'role',
  'aria-label',
  'aria-hidden',
  'open',
  'rowspan',
  'colspan',
  'scope',
  'start',
  'max',
  'min',
  'value',
  'alt',
  'width',
  'height',
  'viewBox',
  'preserveAspectRatio',
  'x',
  'y',
  'cx',
  'cy',
  'r',
  'rx',
  'ry',
  'x1',
  'x2',
  'y1',
  'y2',
  'dx',
  'dy',
  'd',
  'points',
  'transform',
  'opacity',
  'fill',
  'fill-opacity',
  'fill-rule',
  'stroke',
  'stroke-width',
  'stroke-linecap',
  'stroke-linejoin',
  'stroke-dasharray',
  'stroke-opacity',
  'text-anchor',
  'font-family',
  'font-size',
  'font-weight',
  'dominant-baseline',
  'offset',
  'stop-color',
  'stop-opacity',
  'clip-path',
  'marker-end',
  'marker-start',
  'markerWidth',
  'markerHeight',
  'orient',
  'refX',
  'refY',
  'gradientUnits',
  'gradientTransform',
};

String staticHtml(String source) => prepareHtml(source, detectScripts: false).document;

// Avoid reparsing large embedded scripts and images to build the toolbar.
({String document, bool executable}) prepareHtml(String source, {bool detectScripts = true}) {
  if (source.length > maxHtmlBytes) throw const FormatException();
  final doc = html.parse(source);
  final out = StringBuffer('''<!doctype html><html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; form-action 'none'; base-uri 'none'; frame-src 'none'">
<meta name="referrer" content="no-referrer"><meta name="viewport" content="width=device-width,initial-scale=1">
<style>:root{color-scheme:light dark}body{overflow-wrap:anywhere}img,svg{max-width:100%}</style>''');
  var remaining = maxHtmlNodes;
  final outputLimit = (source.length * 3 + 65536).clamp(4 * 1024 * 1024, maxHtmlBytes * 2);
  void emit(dom.Node node, int depth) {
    if (--remaining < 0 || depth > maxHtmlDepth || out.length > outputLimit) throw const FormatException();
    if (node is dom.Text) {
      out.write(htmlEscape.convert(node.data));
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName;
    if (tag == 'style') {
      // No raw end tag can survive an HTML/SVG parser round trip.
      final css = node.text;
      if (!css.contains('<')) out.write('<style>$css</style>');
      return;
    }
    if (tag != 'body' && !_tags.contains(tag)) return;
    out.write('<$tag');
    node.attributes.forEach((key, value) {
      if (key is! String) return;
      if (!_attrs.contains(key) &&
          !(tag == 'img' &&
              key == 'src' &&
              RegExp(r'^data:image/(png|jpeg|gif|webp);base64,', caseSensitive: false).hasMatch(value))) {
        return;
      }
      out.write(' $key="${htmlEscape.convert(value)}"');
    });
    out.write('>');
    if (const {'img', 'br', 'hr', 'col'}.contains(tag)) return;
    for (final child in node.nodes) {
      emit(child, depth + 1);
    }
    out.write('</$tag>');
  }

  for (final child in doc.head?.children ?? <dom.Element>[]) {
    if (child.localName == 'style') emit(child, 0);
  }
  out.write('</head>');
  emit(doc.body!, 0);
  out.write('</html>');
  if (out.length > outputLimit) throw const FormatException();
  return (document: out.toString(), executable: detectScripts && _hasScript(doc));
}

bool hasInlineJavaScript(String source) => _hasScript(html.parse(source));

bool _hasScript(dom.Document doc) {
  final pending = <dom.Element>[...doc.children];
  while (pending.isNotEmpty) {
    final element = pending.removeLast();
    pending.addAll(element.children);
    if (element.attributes.keys.any(
      (key) =>
          key is String &&
          key.startsWith('on') &&
          key.length > 2 &&
          element.attributes[key]!.trim().isNotEmpty,
    )) {
      return true;
    }
    if (element.localName != 'script' ||
        element.attributes.containsKey('src') ||
        element.attributes.containsKey('href') ||
        element.text.trim().isEmpty) {
      continue;
    }
    final type = (element.attributes['type'] ?? '').trim().toLowerCase();
    if (const {
      '',
      'module',
      'text/javascript',
      'application/javascript',
      'text/ecmascript',
      'application/ecmascript',
    }.contains(type)) {
      return true;
    }
  }
  return false;
}
