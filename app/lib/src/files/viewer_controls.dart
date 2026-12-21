import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';

/// Navigation is scoped to the calling collection, never the entire workspace.
class ViewerGallery {
  const ViewerGallery(
    this.index,
    this.count,
    this.select, {
    this.toggleFilmstrip,
    this.filmstripVisible = false,
  });
  final VoidCallback? toggleFilmstrip;
  final bool filmstripVisible;
  final int index, count;
  final ValueChanged<int> select;

  VoidCallback? get previous => index > 0 ? () => select(index - 1) : null;
  VoidCallback? get next => index + 1 < count ? () => select(index + 1) : null;

  void swipe(Offset delta) {
    if (delta.dx.abs() < 56 || delta.dx.abs() < delta.dy.abs() * 1.5) return;
    (delta.dx < 0 ? next : previous)?.call();
  }
}

/// Keep each set of related commands together when the controls wrap on phones.
class ViewerControls extends StatelessWidget {
  const ViewerControls({this.gallery, this.commands = const [], super.key});
  final ViewerGallery? gallery;
  final List<Widget> commands;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Padding(
      padding: const EdgeInsets.all(TRSpacing.large),
      child: TRToolbar(
        wrap: true,
        children: [
          if (gallery case final g?)
            TRToolbarGroup(
              children: [
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  label: l.viewerPreviousFile,
                  icon: const Icon(LucideIcons.chevronLeft),
                  onPressed: g.previous,
                ),
                Semantics(
                  liveRegion: true,
                  child: TRText('${g.index + 1} / ${g.count}', variant: TRTextVariant.label),
                ),
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  label: l.viewerNextFile,
                  icon: const Icon(LucideIcons.chevronRight),
                  onPressed: g.next,
                ),
                if (g.toggleFilmstrip case final toggle?)
                  Semantics(
                    toggled: g.filmstripVisible,
                    child: TRIconButton(
                      appearance: g.filmstripVisible ? TRAppearance.solid : TRAppearance.ghost,
                      label: l.viewerFilmstrip,
                      icon: const Icon(LucideIcons.galleryHorizontal),
                      onPressed: toggle,
                    ),
                  ),
              ],
            ),
          if (commands.isNotEmpty) TRToolbarGroup(children: commands),
        ],
      ),
    );
  }
}

class ViewerZoom extends StatelessWidget {
  const ViewerZoom({required this.out, required this.indicator, required this.zoomIn, super.key});
  final VoidCallback? out, zoomIn;
  final Widget indicator;
  @override
  Widget build(BuildContext context) => TRToolbarGroup(
    children: [
      TRIconButton(
        appearance: TRAppearance.ghost,
        label: context.l10n.viewerZoomOut,
        icon: const Icon(LucideIcons.minus),
        onPressed: out,
      ),
      indicator,
      TRIconButton(
        appearance: TRAppearance.ghost,
        label: context.l10n.viewerZoomIn,
        icon: const Icon(LucideIcons.plus),
        onPressed: zoomIn,
      ),
    ],
  );
}
