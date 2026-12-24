import '../action_roles.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'gallery_motion.dart';
import 'preview.dart';

/// Navigation is scoped to the calling collection, never the entire workspace.
class ViewerGallery {
  const ViewerGallery(
    this.index,
    this.count,
    this.select, {
    this.motion,
    this.start = 0,
    this.total,
    this.extend,
    this.toggleFilmstrip,
    this.filmstripVisible = false,
  });
  final GalleryMotion? motion;
  final VoidCallback? toggleFilmstrip;
  final bool filmstripVisible;
  final int index, count, start;
  final int? total;
  final ValueChanged<bool>? extend;
  int get displayCount => total ?? count;
  final ValueChanged<int> select;

  VoidCallback? get previous => index > 0 ? () => select(index - 1) : null;
  VoidCallback? get next => index + 1 < count ? () => select(index + 1) : null;
}

/// What the viewer shell lends every renderer: the file header, the gallery
/// and whether immersive content has hidden the chrome.
class ViewerChrome {
  const ViewerChrome({this.header, this.gallery, this.onAttach, this.visible = true, this.toggle});
  final Widget? header;
  final VoidCallback? onAttach;
  final ViewerGallery? gallery;
  final bool visible;

  /// Shows or hides the chrome, e.g. on a tap on a picture.
  final VoidCallback? toggle;
}

/// One frame for every file kind and state: the header stays on top, the
/// body keeps its rect and commands stay in one rail at the bottom. Gallery
/// navigation always leads the rail so it does not move between files.
class ViewerScaffold extends StatelessWidget {
  const ViewerScaffold({
    required this.body,
    this.chrome,
    this.leading = const [],
    this.middle,
    this.interactiveMiddle = false,
    this.trailing = const [],
    this.actions = const [],
    this.overlay,
    this.preview,
    this.swipe = true,
    super.key,
  });
  final ViewerChrome? chrome;
  final Widget body;
  final List<Widget> leading;
  final Widget? middle;
  final bool interactiveMiddle;
  final List<Widget> trailing;
  final List<TRViewerAction> actions;
  final Widget? overlay;

  /// The loaded preview, for the gallery's swipe viewport.
  final Preview? preview;

  /// Whether this scaffold supplies the gallery swipe viewport. Renderers
  /// that own pointer gestures supply their own.
  final bool swipe;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final gallery = chrome?.gallery;
    final visible = chrome?.visible ?? true;
    // The rails sit on the pane surface; content rests on the muted canvas.
    Widget content = ColoredBox(color: context.tinyrackTheme.surfaceMuted, child: body);
    final motion = gallery?.motion;
    if (swipe && motion != null) content = motion.viewport(gallery!.index, preview, content);
    if (chrome?.onAttach case final attach?) {
      content = TRContextMenu(
        menuChildren: [TRMenuItem(onPressed: attach, child: Text(l.chatAttachToMessage))],
        child: content,
      );
    }
    final galleryActions = <TRViewerAction>[
      if (gallery != null) ...[
        TRViewerAction(
          label: l.viewerPreviousFile,
          icon: LucideIcons.chevronLeft,
          onPressed: gallery.previous,
        ),
        TRViewerAction(label: l.viewerNextFile, icon: LucideIcons.chevronRight, onPressed: gallery.next),
        if (gallery.toggleFilmstrip case final toggle?)
          TRViewerAction(
            label: l.viewerFilmstrip,
            icon: LucideIcons.galleryHorizontal,
            selected: gallery.filmstripVisible,
            onPressed: toggle,
          ),
      ],
    ];
    Widget button(TRViewerAction action) {
      final selected = action.selected;
      final icon = TRIconButton(
        appearance: selected == null ? AppAction.auxiliary : AppAction.filter(selected),
        label: action.label,
        icon: Icon(action.icon),
        onPressed: action.onPressed,
      );
      return selected == null ? icon : Semantics(toggled: selected, child: icon);
    }

    final galleryReserve = gallery == null ? null : '${gallery.displayCount} / ${gallery.displayCount}';
    final counter = gallery == null || galleryReserve == null
        ? null
        : TRViewerReadout(
            '${gallery.start + gallery.index + 1} / ${gallery.displayCount}',
            reserve: galleryReserve,
            liveRegion: true,
          );
    final separator = gallery != null && (leading.isNotEmpty || middle != null)
        ? const TRToolbarSeparator()
        : null;
    return LayoutBuilder(
      builder: (context, box) {
        // A flexible middle disables scrolling. Table dimensions may shrink
        // to a glyph; a seek control needs a full target.
        bool needsMenu(String reserve) {
          final size = TRUiDensityScope.resolveSize(context, null);
          final control = TRControlMetrics.heightOf(size);
          final gap = TRViewerToolbar.gapOf(context);
          final fixed = [...leading, ?separator, ...trailing];
          final middleWidth = interactiveMiddle ? control : TRControlMetrics.iconSizeOf(size);
          final commandsWidth = galleryActions.length * (control + gap);
          final requiredWidth = fixed.fold<double>(
            TRViewerReadout.widthOf(context, reserve) +
                gap +
                middleWidth +
                (actions.isEmpty ? commandsWidth : commandsWidth + control + gap),
            (width, item) =>
                width +
                gap +
                switch (item) {
                  TRViewerReadout(:final reserve) => TRViewerReadout.widthOf(context, reserve),
                  TRToolbarSeparator() => TRControlMetrics.borderWidth,
                  _ => control,
                },
          );
          return box.maxWidth < requiredWidth;
        }

        final fold =
            galleryReserve != null &&
            middle != null &&
            box.maxWidth < TRBreakpoints.compact &&
            needsMenu(galleryReserve);
        return TRViewerFrame(
          header: chrome?.header,
          chromeVisible: visible,
          overlay: overlay,
          body: content,
          toolbar: TRViewerToolbar(
            semanticLabel: l.viewerTools,
            leading: [
              if (!fold && galleryActions.isNotEmpty) button(galleryActions.first),
              ?counter,
              if (!fold) ...galleryActions.skip(1).map(button),
              ?separator,
              ...leading,
            ],
            middle: middle,
            trailing: trailing,
            actions: [if (fold) ...galleryActions, ...actions],
          ),
        );
      },
    );
  }
}

/// Zoom commands for a rail [width] wide. Wide rails keep zoom out, the
/// scale readout and zoom in together; compact ones keep only the readout,
/// which resets to 100%, and move the steps into the overflow menu.
({List<Widget> leading, List<TRViewerAction> actions}) viewerZoom(
  BuildContext context, {
  required double width,
  required VoidCallback? out,
  required VoidCallback? zoomIn,
  String? value,
  VoidCallback? reset,
}) {
  final l = context.l10n;
  final readout = value == null ? null : TRViewerReadout.button(value, reserve: '800%', onPressed: reset);
  if (width < TRBreakpoints.compact) {
    return (
      leading: [?readout],
      actions: [
        TRViewerAction(label: l.viewerZoomOut, icon: LucideIcons.minus, onPressed: out),
        TRViewerAction(label: l.viewerZoomIn, icon: LucideIcons.plus, onPressed: zoomIn),
      ],
    );
  }
  return (
    leading: [
      TRIconButton(
        appearance: AppAction.auxiliary,
        label: l.viewerZoomOut,
        icon: const Icon(LucideIcons.minus),
        onPressed: out,
      ),
      ?readout,
      TRIconButton(
        appearance: AppAction.auxiliary,
        label: l.viewerZoomIn,
        icon: const Icon(LucideIcons.plus),
        onPressed: zoomIn,
      ),
    ],
    actions: const [],
  );
}
