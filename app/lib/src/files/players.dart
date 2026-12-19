import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

import '../l10n/localization.dart';
import 'preview.dart';

class PdfBody extends StatefulWidget {
  const PdfBody(this.file, {super.key});
  final Preview file;
  @override
  State<PdfBody> createState() => _PdfBodyState();
}

class _PdfBodyState extends State<PdfBody> {
  final controller = PdfViewerController();
  static int nextDocument = 0;
  final source = 'unum-preview-${nextDocument++}';
  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: PdfViewer.data(
          widget.file.data,
          sourceName: source,
          controller: controller,
          params: PdfViewerParams(
            backgroundColor: context.tinyrackTheme.surfaceMuted,
            errorBannerBuilder: (context, _, _, _) => Center(child: Text(context.l10n.viewerBad)),
          ),
        ),
      ),
      ListenableBuilder(
        listenable: controller,
        builder: (context, _) => controller.isReady
            ? Padding(
                padding: const EdgeInsets.all(TRSpacing.large),
                child: TRToolbar(
                  children: [
                    TRIconButton(
                      appearance: TRAppearance.ghost,
                      label: context.l10n.viewerZoomOut,
                      icon: const Icon(LucideIcons.minus),
                      onPressed: () => controller.zoomDown(),
                    ),
                    TRText(
                      '${controller.pageNumber ?? 1} / ${controller.pageCount}',
                      variant: TRTextVariant.label,
                    ),
                    TRIconButton(
                      appearance: TRAppearance.ghost,
                      label: context.l10n.viewerZoomIn,
                      icon: const Icon(LucideIcons.plus),
                      onPressed: () => controller.zoomUp(),
                    ),
                  ],
                ),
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
