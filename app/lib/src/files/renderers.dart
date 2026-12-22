import '../widgets.dart' show pageMaxWidth;

import 'package:flutter_svg/flutter_svg.dart';
import 'package:highlight/highlight.dart' as syntax;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../l10n/localization.dart';
import 'documents.dart';
import 'picture_gestures.dart';
import 'players.dart';
import 'preview.dart';
import 'source.dart';
import 'text_blocks.dart';
import 'viewer_controls.dart';
import 'viewer_find.dart';

/// Exhaustive dispatch keeps adding a detected format without a renderer a
/// compile-time error. Renderers only see a bounded snapshot, never CoreApi.
class PreviewBody extends StatelessWidget {
  const PreviewBody({
    required this.preview,
    this.gallery,
    this.controlsVisible = true,
    this.toggleControls,
    super.key,
  });
  final ViewerGallery? gallery;
  final bool controlsVisible;
  final VoidCallback? toggleControls;
  final Preview preview;
  @override
  Widget build(BuildContext context) => switch (preview.kind) {
    FileKind.image => _Picture(
      Image.memory(
        preview.data,
        frameBuilder: (_, child, frame, _) => frame == null && gallery?.motion != null
            ? gallery!.motion!.firstFrame(gallery!.index, child)
            : child,
        fit: BoxFit.contain,
        errorBuilder: (c, _, _) => Center(child: Text(c.l10n.viewerBad)),
      ),
      preview: preview,
      key: ObjectKey(preview.data),
      gallery: gallery,
      controlsVisible: controlsVisible,
      toggleControls: toggleControls,
    ),
    FileKind.pdf => PdfBody(preview, gallery: gallery),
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
  const _Picture(
    this.image, {
    this.preview,
    super.key,
    this.gallery,
    this.controlsVisible = true,
    this.toggleControls,
  });
  final Preview? preview;
  final Widget image;
  final ViewerGallery? gallery;
  final bool controlsVisible;
  final VoidCallback? toggleControls;
  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> with SingleTickerProviderStateMixin {
  late final gestures = PictureGestures(this);
  int turns = 0;
  Offset doubleTap = Offset.zero;
  Size? pixels;
  ImageStream? stream;
  late final ImageStreamListener dimensions = ImageStreamListener((info, synchronous) {
    stream?.removeListener(dimensions);
    final image = info.image;
    final size = Size(image.width.toDouble(), image.height.toDouble());
    info.dispose();
    setState(() => pixels = size);
  }, onError: (_, _) => stream?.removeListener(dimensions));

  @override
  void initState() {
    super.initState();
    // Share the Image widget's decode; only retain the first frame's size.
    if (widget.image case Image(:final image)) {
      stream = image.resolve(ImageConfiguration.empty);
      stream!.addListener(dimensions);
    }
  }

  @override
  void dispose() {
    stream?.removeListener(dimensions);
    gestures.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      gestures.layout(
        box.biggest,
        turns.isOdd ? pixels?.flipped : pixels,
        MediaQuery.disableAnimationsOf(context),
      );
      final picture = Listener(
        onPointerDown: gestures.down,
        onPointerMove: gestures.move,
        onPointerCancel: gestures.release,
        onPointerUp: gestures.release,
        child: GestureDetector(
          onTap: widget.toggleControls,
          onDoubleTapDown: (details) => doubleTap = details.localPosition,
          onDoubleTap: () => gestures.zoom(gestures.fitted ? 2.5 : 1, focal: doubleTap),
          child: InteractiveViewer(
            transformationController: gestures.transform,
            // Keep the native gesture arena and wheel/trackpad handling,
            // but constrain the actual picture, not the enclosing box.
            panEnabled: false,
            scaleEnabled: false,
            onInteractionStart: gestures.start,
            onInteractionUpdate: gestures.update,
            onInteractionEnd: gestures.end,
            minScale: 1,
            maxScale: PictureGestures.maxScale,
            trackpadScrollCausesScale: true,
            child: RotatedBox(quarterTurns: turns, child: widget.image),
          ),
        ),
      );
      final gallery = widget.gallery;
      return Stack(
        fit: StackFit.expand,
        children: [
          gallery?.motion?.viewport(gallery.index, widget.preview, picture, fitted: () => gestures.fitted) ??
              picture,
          if (widget.controlsVisible)
            Align(
              alignment: Alignment.bottomCenter,
              child: ValueListenableBuilder(
                valueListenable: gestures.transform,
                builder: (context, matrix, _) => ViewerControls(
                  gallery: widget.gallery,
                  commands: [
                    ViewerZoom(
                      out: gestures.fitted ? null : () => gestures.zoom(gestures.scale / 1.25),
                      indicator: TRButton(
                        appearance: TRAppearance.ghost,
                        onPressed: () => gestures.zoom(1),
                        child: Text('${(gestures.scale * 100).round()}%'),
                      ),
                      zoomIn: gestures.scale >= PictureGestures.maxScale
                          ? null
                          : () => gestures.zoom(gestures.scale * 1.25),
                    ),
                    const TRToolbarSeparator(),
                    TRIconButton(
                      appearance: TRAppearance.ghost,
                      label: context.l10n.viewerRotate,
                      icon: const Icon(LucideIcons.rotateCw),
                      onPressed: () {
                        gestures.reset();
                        setState(() => turns++);
                      },
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    },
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
                return TRPaneHeader.standard(
                  title: TRPaneTitle.custom(
                    TRText(
                      context.l10n.viewerArchiveCount(items.length),
                      variant: TRTextVariant.label,
                      color: TRTextColor.muted,
                    ),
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
  Preview get p => widget.preview;
  String get source => p.text!;
  late final rows = tableRows(source, p.file.extension);
  late final blocks = htmlBlocks(source);
  late final String? formatted = formatJson();
  String? formatJson() {
    if (p.kind != FileKind.json) return null;
    try {
      return prettyJson(source, p.file.extension == 'jsonl');
    } on FormatException {
      return null;
    }
  }

  late final rawBlocks = TextBlocks(source);
  late final formattedBlocks = TextBlocks(formatted!);
  bool get rawSimple => (p.kind != FileKind.json || formatted != null) && rawBlocks.simple;
  late final safe = passiveSvg(source);
  int page = 0;
  Widget table(BuildContext context) {
    final columns = rows.fold<int>(0, (v, r) => r.length > v ? r.length : v);
    final body = rows.skip(1 + page * 50).take(50);
    Widget cell(List<String> row, int i) => TRText.selectable(i >= row.length ? '' : row[i]);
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
    final original = identical(text, source);
    if (!(original ? rawSimple : formattedBlocks.simple)) {
      final lines = original ? rawBlocks : formattedBlocks;
      return ListView.builder(
        itemCount: lines.starts.length,
        itemBuilder: (context, i) => TRText.selectable(lines.text(i), variant: TRTextVariant.code),
      );
    }
    return SingleChildScrollView(
      child: TRCodeBlock(
        code: text,
        wrap: wrap,
        language: languages[p.file.extension],
        highlighter: _highlight(context.tinyrackTheme),
      ),
    );
  }

  Widget document(BuildContext context) {
    final l = context.l10n;
    if (raw) return code(source);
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
        return code(formatted ?? source);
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
                return TRText.selectable(
                  (b.tag == 'li' ? '• ' : '') + b.text,
                  variant: switch (b.tag) {
                    'h1' => TRTextVariant.headingLg,
                    'h2' || 'h3' => TRTextVariant.headingMd,
                    'pre' => TRTextVariant.code,
                    _ => TRTextVariant.body,
                  },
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
    final hasPreview = alternate && (p.kind != FileKind.json || formatted != null);
    if (search) {
      return DocumentFind(blocks: rawBlocks, close: () => setState(() => search = false));
    }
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
    final prose = !raw && (p.kind == FileKind.html || p.kind == FileKind.markdown);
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
                              p.kind == FileKind.text && p.data.length > maxRichBytes || alternate
                                  ? l.viewerPlain
                                  : languages[p.file.extension]?.toUpperCase() ?? 'UTF-8',
                              color: TRTextColor.muted,
                              variant: TRTextVariant.label,
                            ),
                    ),
                  ),
                  if (raw || !hasPreview ? rawSimple : p.kind == FileKind.json && formattedBlocks.simple)
                    TRIconButton(
                      appearance: wrap ? TRAppearance.solid : TRAppearance.ghost,
                      label: l.viewerWrap,
                      icon: const Icon(LucideIcons.wrapText),
                      onPressed: () => setState(() => wrap = !wrap),
                    ),
                  TRIconButton(
                    appearance: TRAppearance.ghost,
                    label: l.viewerSearch,
                    icon: const Icon(LucideIcons.search),
                    onPressed: () => setState(() => search = true),
                  ),
                  TRCopyButton(
                    appearance: TRAppearance.ghost,
                    value: source,
                    idleLabel: l.commonCopy,
                    copiedLabel: l.chatCopied,
                  ),
                ],
              ),
              Expanded(child: body),
            ],
          ),
        ),
      ),
    );
  }
}

TRCodeHighlighter _highlight(TinyrackThemeData colors) => (request) async {
  final nodes = syntax.highlight.parse(request.code, language: request.language).nodes;
  if (nodes == null) return null;
  TextSpan span(syntax.Node n) => TextSpan(
    text: n.value,
    children: n.children?.map(span).toList(),
    style: TextStyle(
      color: switch (n.className) {
        'keyword' || 'type' || 'attr' => colors.infoForeground,
        'string' || 'regexp' => colors.successForeground,
        'number' || 'literal' => colors.warningForeground,
        'comment' => colors.textMuted,
        _ => null,
      },
    ),
  );
  return TRCodeHighlightResult(span: TextSpan(children: nodes.map(span).toList()));
};
