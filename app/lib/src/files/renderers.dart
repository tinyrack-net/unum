import '../widgets.dart' show pageMaxWidth;

import 'package:flutter_svg/flutter_svg.dart';
import 'package:highlight/highlight.dart' as syntax;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../l10n/localization.dart';
import 'documents.dart';
import 'players.dart';
import 'preview.dart';
import 'source.dart';

/// Exhaustive dispatch keeps adding a detected format without a renderer a
/// compile-time error. Renderers only see a bounded snapshot, never CoreApi.
class PreviewBody extends StatelessWidget {
  const PreviewBody({required this.preview, super.key});
  final Preview preview;
  @override
  Widget build(BuildContext context) => switch (preview.kind) {
    FileKind.image => _Picture(
      Image.memory(preview.data, fit: BoxFit.contain, errorBuilder: (c, _, _) => Text(c.l10n.viewerBad)),
    ),
    FileKind.pdf => PdfBody(preview),
    FileKind.video || FileKind.audio => MediaBody(preview),
    FileKind.archive => _Archive(preview),
    FileKind.unknown => Center(child: Text(context.l10n.viewerUnsupported)),
    FileKind.text ||
    FileKind.code ||
    FileKind.json ||
    FileKind.markdown ||
    FileKind.table ||
    FileKind.html ||
    FileKind.svg => _Document(preview),
  };
}

class _Picture extends StatefulWidget {
  const _Picture(this.image);
  final Widget image;
  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  final transform = TransformationController();
  int turns = 0;
  @override
  void dispose() {
    transform.dispose();
    super.dispose();
  }

  void zoom(double factor) {
    final scale = (transform.value.getMaxScaleOnAxis() * factor).clamp(1.0, 8.0);
    transform.value = Matrix4.diagonal3Values(scale, scale, 1);
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: InteractiveViewer(
          alignment: Alignment.center,
          transformationController: transform,
          maxScale: 8,
          child: Center(
            child: RotatedBox(quarterTurns: turns, child: widget.image),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.all(TRSpacing.large),
        child: TRToolbar(
          wrap: true,
          children: [
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: context.l10n.viewerZoomOut,
              icon: const Icon(LucideIcons.minus),
              onPressed: () => zoom(.8),
            ),
            ValueListenableBuilder(
              valueListenable: transform,
              builder: (context, m, _) => TRButton(
                appearance: TRAppearance.ghost,
                onPressed: () => transform.value = Matrix4.identity(),
                child: Text('${(m.getMaxScaleOnAxis() * 100).round()}%'),
              ),
            ),
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: context.l10n.viewerZoomIn,
              icon: const Icon(LucideIcons.plus),
              onPressed: () => zoom(1.25),
            ),
            const TRToolbarSeparator(),
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: context.l10n.viewerRotate,
              icon: const Icon(LucideIcons.rotateCw),
              onPressed: () => setState(() => turns++),
            ),
          ],
        ),
      ),
    ],
  );
}

class _Archive extends StatefulWidget {
  const _Archive(this.preview);
  final Preview preview;
  @override
  State<_Archive> createState() => _ArchiveState();
}

class _ArchiveState extends State<_Archive> {
  late final entries = Future.sync(() => archiveEntries(widget.preview.data, widget.preview.file.name));
  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: entries,
    builder: (context, s) {
      if (s.hasError) return Center(child: Text(context.l10n.viewerBad));
      final items = s.data;
      if (items == null) return const Center(child: TRSpinner());
      if (items.isEmpty) return Center(child: TRText(context.l10n.viewerEmpty, color: TRTextColor.muted));
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: pageMaxWidth),
          child: ListView.builder(
            padding: const EdgeInsets.all(TRSpacing.large),
            itemCount: items.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return TRPaneHeader(
                  title: TRText(
                    context.l10n.viewerArchiveCount(items.length),
                    variant: TRTextVariant.label,
                    color: TRTextColor.muted,
                  ),
                );
              }
              final item = items[i - 1];
              final folder = item.name.endsWith('/');
              final path = item.name.split('/').where((s) => s.isNotEmpty).toList();
              return TRSurface(
                child: TRNavigationRow.staticContent(
                  label: Text(path.lastOrNull ?? item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  description: path.length > 1
                      ? Text(
                          path.take(path.length - 1).join('/'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      : null,
                  leading: Icon(
                    folder ? LucideIcons.folder : LucideIcons.file,
                    color: folder ? context.tinyrackTheme.warning : context.tinyrackTheme.textMuted,
                  ),
                  trailing: folder
                      ? null
                      : TRText(byteLabel(item.size), variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                ),
              );
            },
          ),
        ),
      );
    },
  );
}

class _Document extends StatefulWidget {
  const _Document(this.preview);
  final Preview preview;
  @override
  State<_Document> createState() => _DocumentState();
}

class _DocumentState extends State<_Document> {
  bool raw = false, wrap = true, search = false;
  String query = '';
  Preview get p => widget.preview;
  String get source => p.text!;
  late final rows = tableRows(source, p.file.extension);
  late final blocks = htmlBlocks(source);
  late final formatted = prettyJson(source, p.file.extension == 'jsonl');
  late final safe = passiveSvg(source);
  int page = 0;
  Widget table(BuildContext context) {
    final columns = rows.fold<int>(0, (v, r) => r.length > v ? r.length : v);
    final body = rows.skip(1 + page * 50).take(50);
    Widget cell(List<String> row, int i) => SelectableText(i >= row.length ? '' : row[i]);
    final l = context.l10n;
    final paged = rows.length > 51;
    return SingleChildScrollView(
      child: Align(
        alignment: Alignment.topLeft,
        child: TRTable(
          caption: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: TRSpacing.small,
            children: [
              Text(l.viewerDimensions(columns, rows.length - 1)),
              if (paged) ...[
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  label: l.viewerPrevious,
                  icon: const Icon(LucideIcons.chevronLeft),
                  onPressed: page == 0 ? null : () => setState(() => page--),
                ),
                Text('${page + 1} / ${((rows.length - 1) / 50).ceil()}'),
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  label: l.viewerNext,
                  icon: const Icon(LucideIcons.chevronRight),
                  onPressed: (page + 1) * 50 >= rows.length - 1 ? null : () => setState(() => page++),
                ),
              ],
            ],
          ),
          striped: true,
          columns: [
            const TRTableColumn(label: Text('#')),
            for (var i = 0; i < columns; i++) TRTableColumn(label: cell(rows.first, i)),
          ],
          rows: [
            for (final (n, row) in body.indexed)
              TRTableRow(
                cells: [
                  TRText('${page * 50 + n + 1}', variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                  for (var i = 0; i < columns; i++) cell(row, i),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget code(String text) {
    if (text.length > 65536) {
      final lines = text.split('\n');
      return ListView.builder(
        itemCount: lines.length,
        itemBuilder: (context, i) =>
            SelectableText(lines[i], style: TRTypography.resolve(context, TRTextVariant.code)),
      );
    }
    return SingleChildScrollView(
      child: TRCodeBlock(
        code: text,
        wrap: wrap,
        language: languages[p.file.extension],
        highlighter: _highlight,
      ),
    );
  }

  Widget document(BuildContext context) {
    final l = context.l10n;
    if (search) {
      final lines = source
          .split('\n')
          .indexed
          .where((line) => line.$2.toLowerCase().contains(query.toLowerCase()))
          .toList();
      if (lines.isEmpty) return Center(child: TRText(l.viewerNoMatch, color: TRTextColor.muted));
      return ListView.builder(
        itemCount: lines.length,
        itemBuilder: (context, i) => Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRSpacing.medium,
          children: [
            TRText('${lines[i].$1 + 1}', color: TRTextColor.muted, variant: TRTextVariant.code),
            Expanded(child: SelectableText(lines[i].$2)),
          ],
        ),
      );
    }
    if (raw || source.length > 512 * 1024) return code(source);
    switch (p.kind) {
      case FileKind.markdown:
        return SingleChildScrollView(
          child: TRCard(
            padding: TRCardPadding.lg,
            semanticContainer: false,
            child: ChatMarkdown(source, localOnly: true),
          ),
        );
      case FileKind.table:
        return table(context);
      case FileKind.json:
        return code(formatted);
      case FileKind.svg:
        if (!safe) throw const FormatException();
        return _Picture(SvgPicture.string(source, errorBuilder: (_, _, _) => Text(l.viewerBad)));
      case FileKind.html:
        return Align(
          alignment: Alignment.topCenter,
          child: TRCard(
            semanticContainer: false,
            padding: TRCardPadding.lg,
            child: ListView.separated(
              shrinkWrap: true,
              separatorBuilder: (_, _) => const SizedBox(height: TRSpacing.medium),
              itemCount: blocks.length + 1,
              itemBuilder: (context, i) {
                if (i == 0) {
                  return TRText(l.viewerStatic, variant: TRTextVariant.caption, color: TRTextColor.muted);
                }
                final b = blocks[i - 1];
                return SelectableText(
                  (b.tag == 'li' ? '• ' : '') + b.text,
                  style: TRTypography.resolve(context, switch (b.tag) {
                    'h1' => TRTextVariant.headingLg,
                    'h2' || 'h3' => TRTextVariant.headingMd,
                    'pre' => TRTextVariant.code,
                    _ => TRTextVariant.body,
                  }),
                );
              },
            ),
          ),
        );
      default:
        return code(source);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final alternate = p.kind != FileKind.code && p.kind != FileKind.text;
    Widget body;
    try {
      body = document(context);
    } catch (_) {
      body = Column(
        children: [
          Text(l.viewerBad),
          Expanded(child: code(source)),
        ],
      );
    }
    final hasPreview = alternate && source.length <= 512 * 1024;
    final prose = !search && !raw && (p.kind == FileKind.html || p.kind == FileKind.markdown);
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: prose ? TRMeasurements.overlayWidthMd + TRMeasurements.measureLg : pageMaxWidth,
        ),
        child: Padding(
          padding: const EdgeInsets.all(TRSpacing.large),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.medium,
            children: [
              Row(
                spacing: TRSpacing.small,
                children: [
                  if (search)
                    Expanded(
                      child: TRTextField(
                        autofocus: true,
                        placeholder: l.commonSearch,
                        leadingIcon: LucideIcons.search,
                        onChanged: (v) => setState(() => query = v),
                      ),
                    )
                  else
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: hasPreview
                            ? TRButton(
                                appearance: TRAppearance.outline,
                                leading: Icon(raw ? LucideIcons.eye : LucideIcons.code),
                                onPressed: () => setState(() => raw = !raw),
                                child: Text(raw ? l.viewerPreview : l.viewerSource),
                              )
                            : TRText(
                                languages[p.file.extension]?.toUpperCase() ?? 'UTF-8',
                                color: TRTextColor.muted,
                                variant: TRTextVariant.label,
                              ),
                      ),
                    ),
                  if (!search && (raw || !alternate || p.kind == FileKind.json) && source.length <= 65536)
                    TRIconButton(
                      appearance: wrap ? TRAppearance.solid : TRAppearance.ghost,
                      label: l.viewerWrap,
                      icon: const Icon(LucideIcons.wrapText),
                      onPressed: () => setState(() => wrap = !wrap),
                    ),
                  TRIconButton(
                    appearance: TRAppearance.ghost,
                    label: search ? l.commonCancel : l.commonSearch,
                    icon: Icon(search ? LucideIcons.x : LucideIcons.search),
                    onPressed: () => setState(() {
                      search = !search;
                      query = '';
                    }),
                  ),
                  if (!search)
                    TRCopyButton(
                      appearance: TRAppearance.ghost,
                      value: source,
                      idleLabel: l.commonCopy,
                      copiedLabel: l.chatCopied,
                    ),
                ],
              ),
              if (p.truncated || alternate && !hasPreview)
                TRText(l.viewerLarge, color: TRTextColor.muted, variant: TRTextVariant.bodySm),
              Expanded(child: body),
            ],
          ),
        ),
      ),
    );
  }
}

Future<TRCodeHighlightResult?> _highlight(TRCodeHighlightRequest request) async {
  final nodes = syntax.highlight.parse(request.code, language: request.language).nodes;
  if (nodes == null) return null;
  final dark = request.brightness == Brightness.dark;
  TextSpan span(syntax.Node n) => TextSpan(
    text: n.value,
    children: n.children?.map(span).toList(),
    style: TextStyle(
      color: switch (n.className) {
        'keyword' || 'type' || 'attr' => Color(dark ? 0xffc4a7ff : 0xff7130a5),
        'string' || 'regexp' => Color(dark ? 0xff95dcac : 0xff12603b),
        'number' || 'literal' => Color(dark ? 0xffffbf80 : 0xff944506),
        'comment' => Color(dark ? 0xffa4a9b0 : 0xff596270),
        _ => null,
      },
    ),
  );
  return TRCodeHighlightResult(span: TextSpan(children: nodes.map(span).toList()));
}
