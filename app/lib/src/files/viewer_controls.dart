import '../action_roles.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'gallery_motion.dart';
import 'preview.dart';

/// Navigation is scoped to the calling collection, never the entire workspace.
class ViewerGallery {
  const ViewerGallery(this.index, this.count, this.select, {this.motion, this.start = 0, this.total});
  final GalleryMotion? motion;
  final int index, count, start;
  final int? total;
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
    final navigation = <Widget>[
      if (gallery != null) ...[
        TRIconButton(
          appearance: AppAction.auxiliary,
          label: l.viewerPreviousFile,
          icon: const Icon(LucideIcons.chevronLeft),
          onPressed: gallery.previous,
        ),
        TRViewerReadout(
          '${gallery.start + gallery.index + 1} / ${gallery.displayCount}',
          reserve: '${gallery.displayCount} / ${gallery.displayCount}',
          liveRegion: true,
        ),
        TRIconButton(
          appearance: AppAction.auxiliary,
          label: l.viewerNextFile,
          icon: const Icon(LucideIcons.chevronRight),
          onPressed: gallery.next,
        ),
        if (leading.isNotEmpty || middle != null) const TRToolbarSeparator(),
      ],
    ];
    // A horizontal table, zoomed document or embedded HTML view may own the
    // entire canvas. The header is also a swipe target, outside that arena.
    final header = chrome?.header;
    Widget frame(bool separateSeek) => TRViewerFrame(
      header: header != null && motion != null ? motion.swipeTarget(gallery!.index, preview, header) : header,
      chromeVisible: visible,
      overlay: separateSeek
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ?overlay,
                SizedBox(
                  height: TRControlMetrics.heightOf(TRUiDensityScope.resolveSize(context, null)),
                  child: middle,
                ),
              ],
            )
          : overlay,
      body: content,
      toolbar: TRViewerToolbar(
        semanticLabel: l.viewerTools,
        leading: [...navigation, ...leading],
        middle: separateSeek ? null : middle,
        trailing: trailing,
        actions: actions,
      ),
    );
    // Narrow media rails keep both arrows; give seeking the full overlay width.
    if (!interactiveMiddle || gallery == null) return frame(false);
    return LayoutBuilder(builder: (_, box) => frame(box.maxWidth < TRBreakpoints.compact));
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
