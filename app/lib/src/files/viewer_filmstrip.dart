import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'file_layout.dart';
import 'source.dart';
import 'thumbnail.dart';
import 'viewer_controls.dart';

class ViewerFilmstrip extends StatefulWidget {
  const ViewerFilmstrip({required this.files, required this.gallery, super.key});
  final List<FileSource> files;
  final ViewerGallery gallery;

  @override
  State<ViewerFilmstrip> createState() => _ViewerFilmstripState();
}

class _ViewerFilmstripState extends State<ViewerFilmstrip> {
  static const strip = FileStripLayout.filmstrip;
  ScrollController? scroll;
  (int, double)? revealed;
  int previousStart = 0;
  void nearEdge() {
    final position = scroll!.position;
    if (position.extentBefore < strip.extent * 3) widget.gallery.extend?.call(true);
    if (position.extentAfter < strip.extent * 3) widget.gallery.extend?.call(false);
  }

  @override
  void dispose() {
    scroll?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final gallery = widget.gallery;
      final width = box.maxWidth;
      final offset = strip.centeredOffset(index: gallery.index, count: gallery.count, viewport: width);
      // Start at the selection even when deep in a long collection. Don't
      // paint (and therefore request) the first thumbnails on the way there.
      final controller = scroll ??= ScrollController(initialScrollOffset: offset, keepScrollOffset: false)
        ..addListener(nearEdge);
      final selection = (gallery.start + gallery.index, width);
      final prepended = previousStart - gallery.start;
      if (revealed != selection || prepended != 0) {
        // When scrolling the strip independently, prepending a page must not
        // recenter the strip on the selected (possibly offscreen) preview.
        final target = revealed == selection && controller.hasClients
            ? controller.offset + prepended * strip.extent
            : offset;
        revealed = selection;
        previousStart = gallery.start;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !controller.hasClients || revealed != selection) return;
          final next = target.clamp(0.0, controller.position.maxScrollExtent);
          if (controller.offset != next) controller.jumpTo(next);
        });
      }
      final colors = context.tinyrackTheme;
      return SizedBox(
        height: strip.extent,
        width: strip.extent * gallery.count,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          controller: controller,
          itemExtent: strip.extent,
          itemCount: gallery.count,
          itemBuilder: (context, i) {
            final file = widget.files[i];
            final selected = i == gallery.index;
            return Padding(
              padding: FileStripLayout.tilePadding,
              child: Semantics(
                button: true,
                selected: selected,
                label: file.name,
                child: TRTooltip(
                  message: file.name,
                  child: TRPressTarget(
                    onTap: () => gallery.select(i),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: selected ? colors.primary : colors.border,
                        borderRadius: const BorderRadius.all(TRRadii.medium),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(TRControlMetrics.accentWidth),
                        child: ClipRRect(
                          borderRadius: const BorderRadius.all(TRRadii.small),
                          child: ColoredBox(
                            color: colors.surfaceMuted,
                            child: FileThumbnail(
                              source: file,
                              fallback: Icon(LucideIcons.file, color: colors.textMuted),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
    },
  );
}
