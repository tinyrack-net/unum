import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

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
  static const extent = TRSpacing.fourExtraLarge + TRSpacing.small;
  ScrollController? scroll;
  (int, double)? revealed;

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
      final total = extent * gallery.count;
      final viewport = width.clamp(0.0, total);
      final offset = ((gallery.index + .5) * extent - viewport / 2).clamp(0.0, total - viewport);
      // Start at the selection even when deep in a long collection. Don't
      // paint (and therefore request) the first thumbnails on the way there.
      final controller = scroll ??= ScrollController(initialScrollOffset: offset, keepScrollOffset: false);
      if (revealed != (gallery.index, width)) {
        revealed = (gallery.index, width);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && controller.hasClients && controller.offset != offset) controller.jumpTo(offset);
        });
      }
      final colors = context.tinyrackTheme;
      return SizedBox(
        height: extent,
        width: extent * gallery.count,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          controller: controller,
          itemExtent: extent,
          itemCount: gallery.count,
          itemBuilder: (context, i) {
            final file = widget.files[i];
            final selected = i == gallery.index;
            return Padding(
              padding: const EdgeInsets.all(TRSpacing.extraSmall),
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
