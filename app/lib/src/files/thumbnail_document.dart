part of 'thumbnail.dart';

// Keep partial documents as plain excerpts. Only complete input reaches a
// structured parser; no author-supplied links, styles or resources are built.
Widget? _excerpt(Uint8List data, FileKind kind, String extension, bool truncated) {
  const cap = 4096;
  if (data.length > cap) {
    data = Uint8List.sublistView(data, 0, cap);
    truncated = true;
  }
  if (truncated) {
    var i = data.length - 1;
    while (i >= 0 && data[i] & 0xc0 == 0x80) {
      i--;
    }
    if (i >= 0 && data[i] >= 0xc0) data = Uint8List.sublistView(data, 0, i);
  }
  final text = utf8.decode(data).trimRight();
  if (text.isEmpty || text.contains('\x00')) return null;
  if (!truncated) {
    switch (kind) {
      case FileKind.table:
        return _Page(rows: tableRows(text, extension).take(10).toList());
      case FileKind.markdown:
        final nodes = md.Document(encodeHtml: false).parse(text);
        return _blocks([
          for (final node in nodes.take(12))
            (tag: node is md.Element ? node.tag : '', text: node.textContent),
        ]);
      case FileKind.html:
        return _blocks(htmlBlocks(text));
      case FileKind.json:
        // Avoid expanding pathological nesting into megabytes of indentation.
        if (RegExp(r'[\[{]').allMatches(text).take(65).length <= 64) {
          return _Page(code: prettyJson(text, extension == 'jsonl'));
        }
      default:
        break;
    }
  }
  return switch (kind) {
    FileKind.code || FileKind.json => _Page(code: text),
    _ => _Page(lines: [(tag: '', text: text)]),
  };
}

typedef _Line = ({String tag, String text});

Widget? _blocks(List<_Line> blocks) {
  final lines = blocks.where((b) => b.text.trim().isNotEmpty).take(12).toList();
  return lines.isEmpty ? null : _Page(lines: lines);
}

Widget? _listing(Uint8List data) {
  // Read directory metadata only. For tar.gz, bound inflation separately
  // and never derive the listing from the outer filename.
  if (data.first == 0x1f) {
    data = const GZipDecoder().decodeBytes(data, maxOutputSize: 1024 * 1024, throwOnError: true);
    if (data.length < 262 || data.first == 0x1f || latin1.decode(data.sublist(257, 262)) != 'ustar') {
      return null;
    }
  }
  final entries = data.first == 0x50
      ? ZipDirectory()
            .headers(InputMemoryStream(data), files: false)
            .take(10)
            .map((h) => (name: h.filename, size: h.uncompressedSize))
      : archiveEntries(data, '').take(10);
  final controls = RegExp(r'[\x00-\x1f\u202a-\u202e\u2066-\u2069]');
  return _blocks([
    for (final entry in entries)
      if (entry.name.length <= 512)
        (tag: 'entry', text: '${entry.name.replaceAll(controls, ' ')}   ${byteLabel(entry.size)}'),
  ]);
}

// Scale the document as a single miniature page rather than reflowing text
// at icon widths. The surrounding thumbnail clips below the visible rows.
class _Page extends StatelessWidget {
  const _Page({this.lines = const [], this.code, this.rows = const []});
  final List<_Line> lines;
  final String? code;
  final List<List<String>> rows;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return FittedBox(
      fit: BoxFit.fitWidth,
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: TRMeasurements.overlayWidthSm,
        child: Padding(
          padding: const EdgeInsets.all(TRSpacing.medium),
          child: rows.isNotEmpty
              ? _table(colors)
              : RichText(
                  maxLines: 16,
                  text: TextSpan(
                    style: (code == null ? TRTypography.body : TRTypography.code).copyWith(
                      color: colors.text,
                    ),
                    children: code != null
                        ? _tokens(code!, colors)
                        : [
                            for (final line in lines)
                              TextSpan(
                                text: '${line.text}\n',
                                style: switch (line.tag) {
                                  'h1' || 'h2' || 'h3' => TRTypography.headingMd.copyWith(color: colors.text),
                                  'entry' => TRTypography.code.copyWith(color: colors.infoForeground),
                                  'pre' => TRTypography.code.copyWith(color: colors.textMuted),
                                  _ => null,
                                },
                              ),
                          ],
                  ),
                ),
        ),
      ),
    );
  }

  Widget _table(TinyrackThemeData colors) {
    final columns = math.min(5, rows.map((r) => r.length).reduce(math.max));
    return Table(
      children: [
        for (final (index, row) in rows.indexed)
          TableRow(
            decoration: BoxDecoration(
              color: index == 0
                  ? colors.infoSurface
                  : index.isOdd
                  ? colors.surface
                  : colors.surfaceMuted,
            ),
            children: [
              for (var i = 0; i < columns; i++)
                Padding(
                  padding: const EdgeInsets.all(TRSpacing.extraSmall),
                  child: Text(
                    i < row.length ? row[i] : '',
                    maxLines: 1,
                    softWrap: false,
                    textScaler: TextScaler.noScaling,
                    style: (index == 0 ? TRTypography.label : TRTypography.bodySm).copyWith(
                      color: colors.text,
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

// A small lexical pass rather than running every full syntax grammar as the
// user scrolls. No recursive matching and a fixed upper bound on span count.
final _token = RegExp(
  r'''(//[^\n]*|#[^\n]*)|("[^"\n]*"|'[^'\n]*')|(\b(?:\d+|true|false|null)\b)|\b(?:class|const|def|fn|function|final|import|let|var|void|int|return|if|else|for|while|async|await|pub|export)\b''',
);

List<TextSpan> _tokens(String code, TinyrackThemeData colors) {
  final spans = <TextSpan>[];
  var start = 0;
  for (final m in _token.allMatches(code).take(80)) {
    if (m.start > start) spans.add(TextSpan(text: code.substring(start, m.start)));
    final color = m[1] != null
        ? colors.textMuted
        : m[2] != null
        ? colors.successForeground
        : m[3] != null
        ? colors.warningForeground
        : colors.infoForeground;
    spans.add(
      TextSpan(
        text: m[0],
        style: TextStyle(color: color),
      ),
    );
    start = m.end;
  }
  spans.add(TextSpan(text: code.substring(start)));
  return spans;
}
