import '../text_roles.dart';
import '../action_roles.dart';

import '../copy_feedback.dart';

import 'package:flutter/scheduler.dart';

import 'package:flutter_svg/flutter_svg.dart';

import '../code_highlighter.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../l10n/localization.dart';
import '../pages/pod_browser.dart' show StaticHtmlSurface;
import 'static_html.dart';
import 'documents.dart';
import 'picture_gestures.dart';
import 'players.dart';
import 'model_viewer.dart';
import 'preview.dart';
import 'source.dart';
import 'text_blocks.dart';
import 'viewer_controls.dart';
import 'viewer_find.dart';

/// Exhaustive dispatch keeps adding a detected format without a renderer a
/// compile-time error. Renderers only see a bounded snapshot, never CoreApi.
class PreviewBody extends StatelessWidget {
  const PreviewBody({required this.preview, this.chrome = const ViewerChrome(), super.key});
  final ViewerChrome chrome;
  final Preview preview;
  ViewerGallery? get gallery => chrome.gallery;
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
      chrome: chrome,
    ),
    FileKind.model => ModelViewer(preview, chrome, key: ObjectKey(preview.data)),
    FileKind.pdf => PdfBody(preview, chrome: chrome),
    FileKind.video || FileKind.audio => MediaBody(preview, chrome: chrome),
    FileKind.archive => _Archive(preview, chrome),
    FileKind.unknown => ViewerScaffold(
      chrome: chrome,
      preview: preview,
      body: Center(child: Text(context.l10n.viewerUnsupported)),
    ),
    FileKind.text ||
    FileKind.code ||
    FileKind.json ||
    FileKind.markdown ||
    FileKind.table ||
    FileKind.html ||
    FileKind.svg => _Document(preview, chrome, key: ObjectKey(preview.data)),
  };
}

/// A zoomable picture with zoom and rotate leading its rail. A document
/// showing an SVG passes its own commands in [before] and [actions].
class _Picture extends StatefulWidget {
  const _Picture(
    this.image, {
    this.preview,
    super.key,
    this.chrome,
    this.before = const [],
    this.actions = const [],
  });
  final Preview? preview;
  final Widget image;
  final ViewerChrome? chrome;
  final List<Widget> before;
  final List<TRViewerAction> actions;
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
    gestures.transform.addListener(zoomed);
    if (widget.image case Image(:final image)) {
      stream = image.resolve(ImageConfiguration.empty);
      stream!.addListener(dimensions);
    }
  }

  @override
  void dispose() {
    stream?.removeListener(dimensions);
    gestures.transform.removeListener(zoomed);
    gestures.dispose();
    super.dispose();
  }

  Widget picture(BuildContext context) => LayoutBuilder(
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
          onTap: widget.chrome?.toggle,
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
      final gallery = widget.chrome?.gallery;
      return gallery?.motion?.viewport(
            gallery.index,
            widget.preview,
            picture,
            fitted: () => gestures.fitted,
          ) ??
          picture;
    },
  );

  // The rail follows the zoom, which also changes while the picture lays
  // out (a resize keeps the visible point). Rebuild it after that frame.
  bool railDirty = false;
  void zoomed() {
    if (railDirty || !mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      railDirty = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        railDirty = false;
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => Builder(
      builder: (context) {
        final child = picture(context);
        final zoom = viewerZoom(
          context,
          width: box.maxWidth,
          out: gestures.fitted ? null : () => gestures.zoom(gestures.scale / 1.25),
          value: '${(gestures.scale * 100).round()}%',
          reset: () => gestures.zoom(1),
          zoomIn: gestures.scale >= PictureGestures.maxScale
              ? null
              : () => gestures.zoom(gestures.scale * 1.25),
        );
        return ViewerScaffold(
          chrome: widget.chrome,
          preview: widget.preview,
          swipe: false,
          leading: [
            ...widget.before,
            if (widget.before.isNotEmpty) const TRToolbarSeparator(),
            ...zoom.leading,
          ],
          actions: [
            ...zoom.actions,
            TRViewerAction(
              label: context.l10n.viewerRotate,
              icon: LucideIcons.rotateCw,
              onPressed: () {
                gestures.reset();
                setState(() => turns++);
              },
            ),
            ...widget.actions,
          ],
          body: child,
        );
      },
    ),
  );
}

class _Archive extends StatefulWidget {
  const _Archive(this.preview, this.chrome);
  final Preview preview;
  final ViewerChrome chrome;
  @override
  State<_Archive> createState() => _ArchiveState();
}

class _ArchiveState extends State<_Archive> {
  late final entries = Future.sync(() => archiveEntries(widget.preview.data, widget.preview.file.name));
  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: entries,
    builder: (context, s) {
      final items = s.data;
      return ViewerScaffold(
        chrome: widget.chrome,
        preview: widget.preview,
        leading: [AppText.hintLabel(items == null ? '' : context.l10n.viewerArchiveCount(items.length))],
        body: s.hasError
            ? Center(child: Text(context.l10n.viewerBad))
            : items == null
            ? const Center(child: TRSpinner())
            : items.isEmpty
            ? Center(child: AppText.secondary(context.l10n.viewerEmpty))
            : TRSurface(
                child: ListView.builder(
                  padding: EdgeInsets.zero,
                  itemCount: items.length,
                  itemBuilder: (context, i) {
                    final item = items[i];
                    final folder = item.name.endsWith('/');
                    final path = item.name.split('/').where((s) => s.isNotEmpty).toList();
                    return TRNavigationRow.staticContent(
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
                      trailing: folder ? null : AppText.support(byteLabel(item.size)),
                    );
                  },
                ),
              ),
      );
    },
  );
}

class _Document extends StatefulWidget {
  const _Document(this.preview, this.chrome, {super.key});
  final Preview preview;
  final ViewerChrome chrome;
  @override
  State<_Document> createState() => _DocumentState();
}

class _DocumentState extends State<_Document> with CopyFeedback<_Document> {
  bool raw = false, wrap = true;
  DocumentSearch? search;
  @override
  Preview copyIdentity(_Document widget) => widget.preview;
  Preview get p => widget.preview;
  String get source => p.text!;
  late final rows = tableRows(source, p.file.extension);
  late final blocks = htmlBlocks(source);
  late final prepared = _prepare();
  ({String document, bool executable})? _prepare() {
    try {
      return prepareHtml(source);
    } on FormatException {
      return null;
    }
  }

  int? run;
  int nextRun = 0;

  bool confirming = false;

  Widget consent(BuildContext context) {
    final l = context.l10n;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(TRLayoutGap.pageInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRLayoutGap.group,
          children: [
            Text(l.viewerJsConfirm),
            Text(l.viewerJsWarning),
            TRActionGroup(
              alignment: WrapAlignment.end,
              children: [
                TRButton(
                  appearance: AppAction.alternative,
                  onPressed: () => setState(() => confirming = false),
                  child: Text(l.commonCancel),
                ),
                TRButton(
                  intent: AppAction.commit,
                  leading: const Icon(LucideIcons.play),
                  onPressed: () => setState(() {
                    confirming = false;
                    run = ++nextRun;
                  }),
                  child: Text(l.viewerJsRun),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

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
  static const pageSize = 50;
  int get pages => ((rows.length - 1) / pageSize).ceil();

  @override
  void dispose() {
    search?.dispose();
    super.dispose();
  }

  Widget table(BuildContext context) {
    final columns = rows.fold<int>(0, (v, r) => r.length > v ? r.length : v);
    final body = rows.skip(1 + page * pageSize).take(pageSize);
    Widget cell(List<String> row, int i) => TRText.selectable(i >= row.length ? '' : row[i]);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(TRLayoutGap.pageInset),
      child: Align(
        alignment: Alignment.topLeft,
        child: TRTable(
          striped: true,
          columns: [
            const TRTableColumn(label: Text('#')),
            for (var i = 0; i < columns; i++) TRTableColumn(label: cell(rows.first, i)),
          ],
          rows: [
            for (final (n, row) in body.indexed)
              TRTableRow(
                cells: [
                  AppText.support('${page * pageSize + n + 1}'),
                  for (var i = 0; i < columns; i++) cell(row, i),
                ],
              ),
          ],
        ),
      ),
    );
  }

  // Fill short documents without bounding the scroll extent of long ones.
  Widget _documentViewport(Widget child) => LayoutBuilder(
    builder: (_, box) => SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: box.maxHeight),
        child: child,
      ),
    ),
  );

  Widget code(String text) {
    final original = identical(text, source);
    if (!(original ? rawSimple : formattedBlocks.simple)) {
      final lines = original ? rawBlocks : formattedBlocks;
      return ListView.builder(
        padding: const EdgeInsets.all(TRLayoutGap.pageInset),
        itemCount: lines.starts.length,
        itemBuilder: (context, i) => AppText.selectableCode(lines.text(i)),
      );
    }
    return _documentViewport(
      TRCodeBlock(
        framed: false,
        code: text,
        wrap: wrap,
        language: languages[p.file.extension],
        highlighter: codeHighlighter(context.tinyrackTheme),
      ),
    );
  }

  bool get alternate => p.kind != FileKind.code && p.kind != FileKind.text;
  bool get hasPreview => alternate && (p.kind != FileKind.json || formatted != null);
  bool get canWrap => raw || !hasPreview ? rawSimple : p.kind == FileKind.json && formattedBlocks.simple;

  Widget document(BuildContext context) {
    final l = context.l10n;
    if (!hasPreview || raw) return code(source);
    switch (p.kind) {
      case FileKind.markdown:
        return _documentViewport(
          TRSurface(
            child: Padding(
              padding: const EdgeInsets.all(TRLayoutGap.pageInset),
              child: ChatMarkdown(source, localOnly: true),
            ),
          ),
        );
      case FileKind.table:
        return table(context);
      case FileKind.json:
        return code(formatted ?? source);
      case FileKind.html:
        if (confirming) return consent(context);
        if (prepared == null) return code(source);
        return StaticHtmlSurface(
          key: ValueKey(run ?? Theme.of(context).brightness),
          interactive: run != null,
          dark: Theme.of(context).brightness == Brightness.dark,
          document: run == null ? prepared!.document : source,
          fallback: run != null
              ? Center(child: Text(l.viewerJsFailed))
              : Builder(
                  builder: (context) => TRSurface(
                    child: ListView.separated(
                      padding: const EdgeInsets.all(TRLayoutGap.pageInset),
                      separatorBuilder: (_, _) => const SizedBox(height: TRLayoutGap.group),
                      itemCount: blocks.length,
                      itemBuilder: (context, i) {
                        final b = blocks[i];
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
                ),
        );
      default:
        return code(source);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) => rail(context, box.maxWidth));

  // Compact rails hold the gallery and a readout; the mode switch and page
  // steps move into the overflow menu instead of scrolling the rail.
  Widget rail(BuildContext context, double width) {
    final compact = width < TRViewerToolbar.compactWidth;
    final l = context.l10n;
    final finding = search;
    final svg = p.kind == FileKind.svg && hasPreview && !raw && finding == null && safe;
    final switches = hasPreview;
    final pager = p.kind == FileKind.table && hasPreview && !raw && finding == null && pages > 1;
    // Preview and source switch through one toggle command, so the rail
    // has the same shape for every document. Dimensions shrink first; the
    // page readout keeps its width.
    final scriptControls = p.kind == FileKind.html && prepared?.executable == true;
    final canRun = !confirming && !raw && finding == null;
    final leading = <Widget>[
      if (scriptControls) ...[
        TRIconButton(
          appearance: AppAction.auxiliary,
          label: run == null ? l.viewerJsRun : l.viewerJsStop,
          icon: Icon(run == null ? LucideIcons.play : LucideIcons.square),
          onPressed: !canRun
              ? null
              : () => setState(() {
                  if (run == null) {
                    confirming = true;
                  } else {
                    run = null;
                  }
                }),
        ),
        TRIconButton(
          appearance: AppAction.auxiliary,
          label: l.viewerJsRestart,
          icon: const Icon(LucideIcons.rotateCw),
          onPressed: run == null ? null : () => setState(() => run = ++nextRun),
        ),
      ],
      if (!switches)
        AppText.hintLabel(
          p.kind == FileKind.text && p.data.length > maxRichBytes || alternate
              ? l.viewerPlain
              : languages[p.file.extension]?.toUpperCase() ?? 'UTF-8',
        ),
    ];
    final middle = p.kind == FileKind.table && hasPreview && !raw && finding == null
        ? AppText.hintLabel(
            l.viewerDimensions(rows.fold<int>(0, (v, r) => r.length > v ? r.length : v), rows.length - 1),
            maxLines: 1,
          )
        : null;
    final trailing = <Widget>[
      if (pager) ...[
        if (!compact)
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.viewerPrevious,
            icon: const Icon(LucideIcons.chevronLeft),
            onPressed: page == 0 ? null : () => setState(() => page--),
          ),
        TRViewerReadout('${page + 1} / $pages', reserve: '$pages / $pages'),
        if (!compact)
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.viewerNext,
            icon: const Icon(LucideIcons.chevronRight),
            onPressed: page + 1 >= pages ? null : () => setState(() => page++),
          ),
      ],
    ];
    final actions = [
      if (switches)
        TRViewerAction(
          label: l.viewerSource,
          icon: LucideIcons.codeXml,
          selected: raw,
          onPressed: () => setState(() {
            confirming = false;
            run = null;
            raw = !raw;
          }),
        ),
      if (pager && compact) ...[
        TRViewerAction(
          label: l.viewerPrevious,
          icon: LucideIcons.chevronLeft,
          onPressed: page == 0 ? null : () => setState(() => page--),
        ),
        TRViewerAction(
          label: l.viewerNext,
          icon: LucideIcons.chevronRight,
          onPressed: page + 1 >= pages ? null : () => setState(() => page++),
        ),
      ],
      TRViewerAction(
        label: l.viewerWrap,
        icon: LucideIcons.wrapText,
        selected: wrap,
        // Kept in place, but only source shown as one block can wrap.
        onPressed: canWrap && finding == null ? () => setState(() => wrap = !wrap) : null,
      ),
      TRViewerAction(
        label: l.viewerSearch,
        icon: LucideIcons.search,
        selected: finding != null,
        onPressed: () => setState(() {
          if (finding == null) {
            confirming = false;
            run = null;
            search = DocumentSearch(rawBlocks);
          } else {
            finding.dispose();
            search = null;
          }
        }),
      ),
      TRViewerAction(
        label: copied ? l.chatCopied : l.commonCopy,
        icon: copied ? LucideIcons.check : LucideIcons.copy,
        onPressed: () => copyText(source),
      ),
    ];
    if (svg) {
      return _Picture(
        SvgPicture.string(source, errorBuilder: (_, _, _) => Text(l.viewerBad)),
        preview: p,
        chrome: widget.chrome,
        before: leading,
        actions: actions,
      );
    }
    Widget body;
    if (finding != null) {
      body = DocumentMatches(search: finding);
    } else {
      try {
        if (p.kind == FileKind.svg && hasPreview && !raw && !safe) throw const FormatException();
        body = document(context);
      } catch (_) {
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                TRLayoutGap.pageInset,
                TRLayoutGap.pageInset,
                TRLayoutGap.pageInset,
                0,
              ),
              child: Text(l.viewerBad),
            ),
            Expanded(child: code(source)),
          ],
        );
      }
    }
    return ViewerScaffold(
      chrome: widget.chrome,
      preview: p,
      overlay: finding == null
          ? null
          : DocumentFindBar(
              search: finding,
              close: () => setState(() {
                finding.dispose();
                search = null;
              }),
            ),
      leading: leading,
      middle: middle,
      trailing: trailing,
      actions: actions,
      body: body,
    );
  }
}
