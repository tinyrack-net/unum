import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

import '../l10n/localization.dart';
import 'pdf_thumbnails.dart';
import 'preview.dart';
import 'viewer_controls.dart';
import 'viewer_find.dart';

class PdfBody extends StatefulWidget {
  const PdfBody(this.file, {this.gallery, super.key});
  final ViewerGallery? gallery;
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
    builder: (context, _) => Column(
      children: [
        ViewerFindBar(
          changed: (query) {
            search.resetTextSearch();
            if (query.isNotEmpty) search.startTextSearch(query, maxResults: 10000);
          },
          close: close,
          select: search.goToMatchOfIndex,
          index: search.currentIndex ?? 0,
          count: search.matches.length,
          partial: !search.isSearchComplete,
        ),
        if (search.searchError != null)
          TRText(context.l10n.viewerBad)
        else if (search.isSearching)
          const TRSpinner()
        else if (search.pattern != null && search.matches.isEmpty)
          TRText(context.l10n.viewerNoMatches, color: TRTextColor.muted),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (finding || paging)
        Padding(
          padding: const EdgeInsets.all(TRSpacing.large),
          child: finding
              ? findBar(context)
              : ViewerPageField(
                  count: controller.pageCount,
                  close: close,
                  go: (page) {
                    close();
                    // Closing the field restores the toolbar and thumbnail rail.
                    // Navigate against the resulting viewport, not the old one.
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && controller.isReady) {
                        controller.goToPage(pageNumber: page, duration: Duration.zero);
                      }
                    });
                  },
                ),
        ),
      Expanded(
        key: const ValueKey('pdf'),
        child: LayoutBuilder(
          builder: (context, box) {
            final side = box.maxWidth >= TRBreakpoints.compact || box.maxHeight < TRMeasurements.measureLg;
            final page = Flex(
              direction: side ? Axis.horizontal : Axis.vertical,
              verticalDirection: side ? VerticalDirection.down : VerticalDirection.up,
              children: [
                if (thumbnails && !finding && !paging)
                  ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) => controller.isReady
                        ? PdfThumbnails(
                            document: controller.document,
                            page: controller.pageNumber ?? 1,
                            axis: side ? Axis.vertical : Axis.horizontal,
                            go: (number) => controller.goToPage(pageNumber: number, duration: Duration.zero),
                          )
                        : const SizedBox.shrink(),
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
            final gallery = widget.gallery;
            return gallery?.motion?.viewport(gallery.index, widget.file, page) ?? page;
          },
        ),
      ),
      if (!finding && !paging)
        ListenableBuilder(
          listenable: controller,
          builder: (context, _) => controller.isReady || widget.gallery != null
              ? ViewerControls(
                  gallery: widget.gallery,
                  commands: [
                    if (controller.isReady) ...[
                      if (controller.pageCount > 1)
                        Semantics(
                          toggled: thumbnails,
                          child: TRIconButton(
                            appearance: thumbnails ? TRAppearance.solid : TRAppearance.ghost,
                            label: context.l10n.viewerPageThumbnails,
                            icon: const Icon(LucideIcons.galleryVertical),
                            onPressed: () => setState(() => thumbnails = !thumbnails),
                          ),
                        ),
                      ViewerZoom(
                        out: () => controller.zoomDown(),
                        indicator: TRButton(
                          appearance: TRAppearance.ghost,
                          onPressed: () => setState(() => paging = true),
                          child: Semantics(
                            label: context.l10n.viewerGoToPage,
                            child: Text('${controller.pageNumber ?? 1} / ${controller.pageCount}'),
                          ),
                        ),
                        zoomIn: () => controller.zoomUp(),
                      ),
                      TRIconButton(
                        appearance: TRAppearance.ghost,
                        label: context.l10n.viewerSearch,
                        icon: const Icon(LucideIcons.search),
                        onPressed: () => setState(() => finding = true),
                      ),
                    ],
                  ],
                )
              : const SizedBox.shrink(),
        ),
    ],
  );
}

class MediaBody extends StatefulWidget {
  const MediaBody(this.file, {super.key});
  final Preview file;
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
  Widget build(BuildContext context) => failed
      ? Center(child: Text(context.l10n.viewerBad))
      : !ready
      ? const Center(child: TRSpinner())
      : controller == null
      ? Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(TRSpacing.large),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: TRMeasurements.overlayWidthMd),
              child: TRCard(
                semanticContainer: false,
                padding: TRCardPadding.lg,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: TRSpacing.large,
                  children: [
                    Icon(
                      LucideIcons.audioLines,
                      size: TRControlMetrics.heightOf(TRUiSize.xl),
                      color: context.tinyrackTheme.info,
                    ),
                    TRText(
                      widget.file.file.name,
                      variant: TRTextVariant.headingSm,
                      maxLines: 2,
                      align: TRTextAlign.center,
                      overflow: TextOverflow.ellipsis,
                    ),
                    _Transport(player!),
                  ],
                ),
              ),
            ),
          ),
        )
      : Column(
          children: [
            Expanded(child: Video(controller: controller!, controls: null)),
            TRSurface(
              child: Padding(padding: const EdgeInsets.all(TRSpacing.medium), child: _Transport(player!)),
            ),
          ],
        );
}

class _Transport extends StatelessWidget {
  const _Transport(this.player);
  final Player player;
  String time(Duration d) {
    final clock = d.toString().split('.').first;
    return d.inHours == 0 ? clock.substring(2) : clock;
  }

  @override
  Widget build(BuildContext context) => Row(
    spacing: TRSpacing.medium,
    children: [
      StreamBuilder(
        stream: player.stream.playing,
        initialData: player.state.playing,
        builder: (context, s) {
          final playing = s.data ?? false;
          return TRIconButton(
            intent: TRIntent.primary,
            uiSize: TRUiSize.lg,
            label: playing ? context.l10n.commonPause : context.l10n.viewerPlay,
            icon: Icon(playing ? LucideIcons.pause : LucideIcons.play),
            onPressed: player.playOrPause,
          );
        },
      ),
      Expanded(
        child: StreamBuilder(
          stream: player.stream.duration,
          initialData: player.state.duration,
          builder: (context, d) => StreamBuilder(
            stream: player.stream.position,
            initialData: player.state.position,
            builder: (context, p) {
              final duration = d.data ?? Duration.zero;
              final position = p.data ?? Duration.zero;
              final max = duration.inMilliseconds.toDouble();
              return Row(
                spacing: TRSpacing.small,
                children: [
                  TRText(time(position), variant: TRTextVariant.bodySm),
                  Expanded(
                    child: TRSlider.controlled(
                      semanticLabel: context.l10n.viewerSeek,
                      enabled: max > 0,
                      value: position.inMilliseconds.toDouble().clamp(0.0, max),
                      max: max > 0 ? max : 1,
                      onValueChange: (v) => player.seek(Duration(milliseconds: v.round())),
                    ),
                  ),
                  TRText(time(duration), variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                ],
              );
            },
          ),
        ),
      ),
    ],
  );
}
