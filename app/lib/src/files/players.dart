import '../product_layout.dart' show AppGap;
import '../action_roles.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

import '../control_sizes.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'pdf_thumbnails.dart';
import 'preview.dart';
import 'viewer_controls.dart';
import 'viewer_find.dart';

class PdfBody extends StatefulWidget {
  const PdfBody(this.file, {this.chrome = const ViewerChrome(), super.key});
  final ViewerChrome chrome;
  final Preview file;
  @override
  State<PdfBody> createState() => _PdfBodyState();
}

class _PdfBodyState extends State<PdfBody> {
  final controller = PdfViewerController();
  static int nextDocument = 0;
  final source = 'unum-preview-${nextDocument++}';
  late final search = PdfTextSearchSession(
    controller,
    contextLength: 0,
    useCompactText: true,
    onNavigateToMatch: (viewer, match) {
      final hit = viewer.calcRectForRectInsidePage(pageNumber: match.pageNumber, rect: match.bounds);
      return viewer.goToPosition(documentOffset: hit.center - viewer.visibleRect.size.center(Offset.zero));
    },
  );
  bool finding = false, paging = false, thumbnails = false;

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  void close() {
    search.resetTextSearch();
    setState(() => finding = paging = false);
  }

  Widget findBar(BuildContext context) => ListenableBuilder(
    listenable: search,
    builder: (context, _) => ViewerFindBar(
      changed: (query) {
        search.resetTextSearch();
        if (query.isNotEmpty) search.startTextSearch(query, maxResults: 10000);
      },
      close: close,
      select: search.goToMatchOfIndex,
      index: search.currentIndex ?? 0,
      count: search.matches.length,
      partial: !search.isSearchComplete,
      // Status replaces the count in place instead of adding a row.
      status: search.searchError != null
          ? Center(child: AppText.error(context.l10n.viewerBad))
          : search.isSearching && search.matches.isEmpty
          ? const Center(child: TRSpinner())
          : search.pattern != null && search.matches.isEmpty
          ? Center(
              child: AppText.support(
                context.l10n.viewerNoMatches,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            )
          : null,
    ),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, frame) =>
        ListenableBuilder(listenable: controller, builder: (context, _) => rail(context, frame.maxWidth)),
  );

  Widget rail(BuildContext context, double width) {
    final l = context.l10n;
    final ready = controller.isReady;
    final count = ready ? controller.pageCount : 0;
    final number = ready ? controller.pageNumber ?? 1 : 1;
    // Before the document opens, the rail is drawn with every command
    // disabled and a reserved readout, so nothing moves when it is ready.
    final reserve = count > 99 ? '$count / $count' : '88 / 88';
    final foldPages = widget.chrome.gallery != null && width < TRBreakpoints.compact;
    final previous = ready && number > 1 ? () => controller.goToPage(pageNumber: number - 1) : null;
    final next = ready && number < count ? () => controller.goToPage(pageNumber: number + 1) : null;
    final zoom = viewerZoom(
      context,
      width: width,
      out: ready ? () => controller.zoomDown() : null,
      zoomIn: ready ? () => controller.zoomUp() : null,
    );
    final viewer = LayoutBuilder(
      builder: (context, box) {
        final side = box.maxWidth >= TRBreakpoints.compact || box.maxHeight < TRMeasurements.measureLg;
        final page = Flex(
          direction: side ? Axis.horizontal : Axis.vertical,
          verticalDirection: side ? VerticalDirection.down : VerticalDirection.up,
          children: [
            if (thumbnails && ready)
              PdfThumbnails(
                document: controller.document,
                page: number,
                axis: side ? Axis.vertical : Axis.horizontal,
                go: (number) => controller.goToPage(pageNumber: number, duration: Duration.zero),
              ),
            Expanded(
              key: const ValueKey('document'),
              child: PdfViewer.data(
                widget.file.data,
                sourceName: source,
                controller: controller,
                params: PdfViewerParams(
                  backgroundColor: context.tinyrackTheme.surfaceMuted,
                  pagePaintCallbacks: [search.pageTextMatchPaintCallback],
                  errorBannerBuilder: (context, _, _, _) => Center(child: Text(context.l10n.viewerBad)),
                ),
              ),
            ),
          ],
        );
        final gallery = widget.chrome.gallery;
        return gallery?.motion?.viewport(gallery.index, widget.file, page) ?? page;
      },
    );
    return ViewerScaffold(
      key: const ValueKey('pdf'),
      chrome: widget.chrome,
      preview: widget.file,
      swipe: false,
      overlay: finding
          ? findBar(context)
          : paging
          ? ViewerPageField(
              count: controller.pageCount,
              close: close,
              go: (page) {
                close();
                // The page field floats over the document, so the viewport
                // is the same before and after it closes.
                if (controller.isReady) controller.goToPage(pageNumber: page, duration: Duration.zero);
              },
            )
          : null,
      leading: [
        if (!foldPages)
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.viewerPrevious,
            icon: const Icon(LucideIcons.chevronLeft),
            onPressed: previous,
          ),
        TRViewerReadout.button(
          ready ? '$number / $count' : '',
          reserve: reserve,
          semanticLabel: l.viewerGoToPage,
          onPressed: ready
              ? () {
                  if (finding) search.resetTextSearch();
                  setState(() {
                    finding = false;
                    paging = !paging;
                  });
                }
              : null,
        ),
        if (!foldPages)
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.viewerNext,
            icon: const Icon(LucideIcons.chevronRight),
            onPressed: next,
          ),
        if (zoom.leading.isNotEmpty) ...[const TRToolbarSeparator(), ...zoom.leading],
      ],
      actions: [
        if (foldPages) ...[
          TRViewerAction(label: l.viewerPrevious, icon: LucideIcons.chevronLeft, onPressed: previous),
          TRViewerAction(label: l.viewerNext, icon: LucideIcons.chevronRight, onPressed: next),
        ],
        ...zoom.actions,
        TRViewerAction(
          label: l.viewerPageThumbnails,
          icon: LucideIcons.galleryVertical,
          selected: thumbnails,
          onPressed: ready && count > 1 ? () => setState(() => thumbnails = !thumbnails) : null,
        ),
        TRViewerAction(
          label: l.viewerSearch,
          icon: LucideIcons.search,
          selected: finding,
          onPressed: ready
              ? () {
                  if (finding) {
                    close();
                  } else {
                    setState(() {
                      paging = false;
                      finding = true;
                    });
                  }
                }
              : null,
        ),
      ],
      body: viewer,
    );
  }
}

class MediaBody extends StatefulWidget {
  const MediaBody(this.file, {this.chrome = const ViewerChrome(), super.key});
  final Preview file;
  final ViewerChrome chrome;
  @override
  State<MediaBody> createState() => _MediaBodyState();
}

class _MediaBodyState extends State<MediaBody> {
  Player? player;
  VideoController? controller;
  StreamSubscription<String>? errors;
  bool failed = false;
  bool ready = false;
  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load() async {
    try {
      MediaKit.ensureInitialized();
      final p = player = Player(configuration: const PlayerConfiguration(protocolWhitelist: ['file']));
      errors = p.stream.error.listen((_) {
        if (mounted) setState(() => failed = true);
      });
      if (widget.file.kind == FileKind.video) controller = VideoController(p);
      final media = await Media.memory(widget.file.data);
      if (!mounted) return;
      await p.open(media, play: false);
      if (mounted) setState(() => ready = true);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  @override
  void dispose() {
    errors?.cancel();
    player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final video = widget.file.kind == FileKind.video;
    final player = ready && !failed ? this.player : null;
    final Widget body = failed
        ? Center(child: Text(context.l10n.viewerBad))
        : !ready
        ? const Center(child: TRSpinner())
        : video
        ? Video(controller: controller!, controls: null)
        : Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(TRLayoutGap.pageInset),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: AppGap.of(context).section,
                children: [
                  Icon(
                    LucideIcons.audioLines,
                    size: UnumSize.previewGlyph,
                    color: context.tinyrackTheme.info,
                  ),
                  AppText.paneTitle(
                    widget.file.file.name,
                    maxLines: 2,
                    align: TRTextAlign.center,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          );
    // Audio and video share the transport rail; it is present, disabled,
    // while the media opens.
    final transport = _Transport(player);
    return LayoutBuilder(
      builder: (context, box) {
        final compactGallery = widget.chrome.gallery != null && box.maxWidth < TRBreakpoints.compact;
        return ViewerScaffold(
          chrome: widget.chrome,
          preview: widget.file,
          leading: [transport.play(context), if (!compactGallery) transport.position(context)],
          middle: transport.seek(context),
          interactiveMiddle: true,
          trailing: [if (!compactGallery) transport.duration(context)],
          overlay: compactGallery
              ? Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    transport.position(context),
                    const TRToolbarSeparator(),
                    transport.duration(context),
                  ],
                )
              : null,
          body: body,
        );
      },
    );
  }
}

class _Transport {
  const _Transport(this.player);
  final Player? player;
  static String time(Duration d) {
    final clock = d.toString().split('.').first;
    return d.inHours == 0 ? clock.substring(2) : clock;
  }

  Duration get _length => player?.state.duration ?? Duration.zero;
  String get _reserve => time(_length).replaceAll(RegExp('[0-9]'), '8');

  Widget play(BuildContext context) {
    final player = this.player;
    return StreamBuilder(
      stream: player?.stream.playing,
      initialData: player?.state.playing ?? false,
      builder: (context, s) {
        final playing = s.data ?? false;
        return TRIconButton(
          appearance: AppAction.auxiliary,
          label: playing ? context.l10n.commonPause : context.l10n.viewerPlay,
          icon: Icon(playing ? LucideIcons.pause : LucideIcons.play),
          onPressed: player?.playOrPause,
        );
      },
    );
  }

  Widget position(BuildContext context) => StreamBuilder(
    stream: player?.stream.position,
    initialData: player?.state.position ?? Duration.zero,
    builder: (context, p) => TRViewerReadout(time(p.data ?? Duration.zero), reserve: _reserve),
  );

  Widget duration(BuildContext context) => StreamBuilder(
    stream: player?.stream.duration,
    initialData: _length,
    builder: (context, d) => TRViewerReadout(time(d.data ?? Duration.zero), reserve: _reserve, muted: true),
  );

  Widget seek(BuildContext context) => StreamBuilder(
    stream: player?.stream.duration,
    initialData: _length,
    builder: (context, d) => StreamBuilder(
      stream: player?.stream.position,
      initialData: player?.state.position ?? Duration.zero,
      builder: (context, p) {
        final max = (d.data ?? Duration.zero).inMilliseconds.toDouble();
        final position = p.data ?? Duration.zero;
        return TRSlider.controlled(
          semanticLabel: context.l10n.viewerSeek,
          enabled: max > 0,
          value: position.inMilliseconds.toDouble().clamp(0.0, max),
          max: max > 0 ? max : 1,
          onValueChange: (v) => player?.seek(Duration(milliseconds: v.round())),
        );
      },
    ),
  );
}
