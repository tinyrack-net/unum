import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import 'actions.dart';
import 'source.dart';
import 'preview.dart';
import 'renderers.dart';
import 'viewer_controls.dart';
import 'viewer_filmstrip.dart';
import 'viewer_info.dart';
export 'source.dart';
export 'actions.dart';

void viewFile(BuildContext context, FileSource file, {List<FileSource>? gallery}) {
  final index = gallery?.indexWhere((item) => identical(item, file)) ?? -1;
  final files = index < 0 ? [file] : List<FileSource>.unmodifiable(gallery!);
  final key = UniqueKey();
  showWorkspacePanel(
    context,
    (close, toggle, expanded) => _Viewer(
      key: key,
      files: files,
      initialIndex: index < 0 ? 0 : index,
      close: close,
      toggle: toggle,
      expanded: expanded,
    ),
  );
}

typedef WorkspacePanel = Widget Function(VoidCallback close, VoidCallback? toggle, bool expanded);

void showWorkspacePanel(BuildContext context, WorkspacePanel buildPanel) {
  // A compact viewer consumes the root Back action (including browser Back)
  // before the chat or shared-files page underneath it.
  if (TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact) {
    showTRViewer<void>(
      context: context,
      builder: (page) => buildPanel(() => Navigator.maybePop(page), null, true),
    );
    return;
  }
  final host = context.findAncestorStateOfType<_FileWorkspaceState>();
  if (host != null) {
    host.open(buildPanel);
    return;
  }
  Navigator.of(context).push(
    PageRouteBuilder<void>(
      pageBuilder: (context, _, _) => ColoredBox(
        color: context.tinyrackTheme.surface,
        child: SafeArea(child: buildPanel(() => Navigator.pop(context), null, true)),
      ),
    ),
  );
}

/// Keeps the conversation mounted across resize, full-screen and back.
class FileWorkspace extends StatefulWidget {
  const FileWorkspace({required this.child, super.key});
  final Widget child;
  @override
  State<FileWorkspace> createState() => _FileWorkspaceState();
}

class _FileWorkspaceState extends State<FileWorkspace> {
  final chat = GlobalKey();
  final panel = GlobalKey();
  WorkspacePanel? current;
  double ratio = .52;
  bool expanded = false;
  void open(WorkspacePanel? file) => setState(() {
    current = file;
    expanded = false;
  });
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final content = KeyedSubtree(key: chat, child: widget.child);
      final file = current;
      if (file == null) return content;
      final wide = TRAdaptiveWidthClass.fromWidth(box.maxWidth).index >= TRAdaptiveWidthClass.expanded.index;
      void close() => open(null);
      final viewer = KeyedSubtree(
        key: panel,
        child: file(close, wide ? () => setState(() => expanded = !expanded) : null, expanded),
      );
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) close();
        },
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
          child: Focus(
            autofocus: true,
            child: wide && !expanded
                ? TRSplitView(
                    first: content,
                    second: viewer,
                    ratio: ratio,
                    minFirstExtent: 360,
                    minSecondExtent: 360,
                    separatorLabel: context.l10n.viewerResize,
                    onRatioChanged: (v) => setState(() => ratio = v),
                  )
                : Stack(
                    fit: StackFit.expand,
                    children: [
                      Offstage(
                        child: TickerMode(enabled: false, child: ExcludeFocus(child: content)),
                      ),
                      viewer,
                    ],
                  ),
          ),
        ),
      );
    },
  );
}

class _Viewer extends StatefulWidget {
  const _Viewer({
    required this.files,
    required this.initialIndex,
    required this.close,
    this.toggle,
    this.expanded = false,
    super.key,
  });
  final List<FileSource> files;
  final int initialIndex;
  final VoidCallback close;
  final VoidCallback? toggle;
  final bool expanded;
  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late int index = widget.initialIndex;
  FileSource get file => widget.files[index];
  late Future<Preview> future = loadPreview(file);
  bool busy = false, controlsVisible = true;
  bool filmstrip = false;
  int direction = 0;
  final focus = FocusNode();

  @override
  void initState() {
    super.initState();
    // A split viewer can open while the chat composer still owns focus.
    focus.requestFocus();
  }

  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  void select(int target) {
    focus.requestFocus();
    if (target == index) return;
    setState(() {
      controlsVisible = true;
      direction = (target - index).sign;
      index = target;
      future = loadPreview(file);
    });
  }

  @override
  Widget build(BuildContext context) {
    final gallery = widget.files.length > 1
        ? ViewerGallery(
            index,
            widget.files.length,
            select,
            filmstripVisible: filmstrip,
            toggleFilmstrip: () => setState(() => filmstrip = !filmstrip),
          )
        : null;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.close,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): ?gallery?.previous,
        const SingleActivator(LogicalKeyboardKey.arrowRight): ?gallery?.next,
      },
      child: Focus(
        focusNode: focus,
        child: Column(
          children: [
            Expanded(
              child: FutureBuilder<Preview>(
                // A new snapshot must not retain the previous file's bytes or player.
                key: ObjectKey(future),
                future: future,
                builder: (context, snapshot) => panel(context, snapshot, gallery),
              ),
            ),
            if (gallery != null && filmstrip && controlsVisible)
              ViewerFilmstrip(files: widget.files, gallery: gallery),
          ],
        ),
      ),
    );
  }

  Widget panel(BuildContext context, AsyncSnapshot<Preview> snapshot, ViewerGallery? gallery) {
    final file = this.file;
    final preview = snapshot.data;
    final l = context.l10n;
    final external = file.canExport && !kIsWeb && canHandOff(file.name);
    Future<void> save([bool open = false]) async {
      if (busy) return;
      setState(() => busy = true);
      try {
        await exportFile(context, file, external: open, original: preview?.original);
      } finally {
        if (mounted) setState(() => busy = false);
      }
    }

    final saveLabel = mobileShare ? l.viewerShare : l.chatDownload;
    final size = file.size ?? preview?.original?.length;
    final error = snapshot.error;
    final colors = context.tinyrackTheme;
    final (icon, tint) = switch (preview?.kind) {
      FileKind.image || FileKind.svg => (LucideIcons.fileImage, colors.info),
      FileKind.table => (LucideIcons.fileSpreadsheet, colors.success),
      FileKind.pdf => (LucideIcons.fileText, colors.danger),
      FileKind.audio => (LucideIcons.audioLines, colors.info),
      FileKind.video => (LucideIcons.fileVideoCamera, colors.info),
      FileKind.archive => (LucideIcons.fileArchive, colors.warning),
      FileKind.code || FileKind.json || FileKind.html => (LucideIcons.fileCode, colors.info),
      _ => (LucideIcons.fileText, colors.textMuted),
    };
    final details = [
      if (file.name.contains('.') && file.extension.length <= 10) file.extension.toUpperCase(),
      if (size != null) byteLabel(size),
    ].join('  ·  ');
    final image = preview?.kind == FileKind.image;
    final immersive = image || preview?.kind == FileKind.video;
    final compact =
        TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact;
    final header = TRPaneHeader(
      leadingAlignment: compact ? TRPaneHeaderLeadingAlignment.glyph : TRPaneHeaderLeadingAlignment.box,
      leading: compact
          ? TRIconButton(
              appearance: TRAppearance.ghost,
              label: l.windowClose,
              icon: const Icon(LucideIcons.x),
              onPressed: widget.close,
            )
          : immersive
          ? null
          : Icon(icon, color: tint),
      title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      description: compact || details.isEmpty
          ? null
          : Text(details, maxLines: 1, overflow: TextOverflow.ellipsis),
      paneActions: [
        if (widget.toggle != null)
          TRPaneAction(
            iconOnly: true,
            label: widget.expanded ? l.viewerRestore : l.viewerExpand,
            icon: widget.expanded ? LucideIcons.minimize : LucideIcons.maximize,
            onPressed: widget.toggle,
          ),
        TRPaneAction(
          iconOnly: true,
          label: l.viewerFileInfo,
          icon: LucideIcons.info,
          onPressed: () async {
            final open = await showViewerInfo(context, file, future, canOpen: compact && external && !busy);
            if (open && context.mounted) await save(true);
          },
        ),
        if (!compact && external)
          TRPaneAction(
            iconOnly: true,
            label: l.viewerOpen,
            icon: LucideIcons.externalLink,
            onPressed: busy ? null : () => save(true),
          ),
        if (file.canExport)
          TRPaneAction(
            iconOnly: true,
            label: saveLabel,
            icon: mobileShare ? LucideIcons.share : LucideIcons.download,
            loading: busy,
            onPressed: busy ? null : () => save(),
          ),
        if (!compact)
          TRPaneAction(iconOnly: true, label: l.windowClose, icon: LucideIcons.x, onPressed: widget.close),
      ],
    );
    Widget body = ColoredBox(
      color: colors.surfaceMuted,
      child: error != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: TRSpacing.large,
                children: [
                  Icon(LucideIcons.fileWarning, color: colors.textMuted),
                  Text(switch (error) {
                    ApiException(status: 404) => l.viewerDeleted,
                    ApiException(status: 401 || 403) => l.viewerDenied,
                    _ => l.coreDownloadFailed,
                  }),
                  TRButton(
                    onPressed: () => setState(() => future = loadPreview(file)),
                    child: Text(l.routerRetry),
                  ),
                ],
              ),
            )
          : preview == null
          ? const Center(child: TRSpinner())
          : preview.kind == FileKind.unknown
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: TRSpacing.medium,
                children: [
                  Icon(
                    LucideIcons.fileQuestion,
                    color: colors.textMuted,
                    size: TRControlMetrics.heightOf(TRUiSize.xl),
                  ),
                  Text(preview.truncated ? l.viewerLarge : l.viewerUnsupported),
                  if (external)
                    TRButton(onPressed: busy ? null : () => save(true), child: Text(l.viewerOpen)),
                  TRButton(
                    intent: TRIntent.primary,
                    leading: Icon(mobileShare ? LucideIcons.share : LucideIcons.download),
                    onPressed: busy || !file.canExport ? null : () => save(),
                    child: Text(saveLabel),
                  ),
                ],
              ),
            )
          : PreviewBody(
              preview: preview,
              gallery: gallery,
              controlsVisible: controlsVisible,
              toggleControls: () => setState(() => controlsVisible = !controlsVisible),
            ),
    );
    // Animate only the new, resolved preview. An outgoing subtree would keep
    // stale bytes, controls and even a playing media session alive.
    if (direction != 0 && preview != null) {
      final reduced = MediaQuery.disableAnimationsOf(context);
      final travel = Offset(TRSpacing.twoExtraLarge / MediaQuery.sizeOf(context).width, 0);
      final slide = Tween<Offset>(begin: direction > 0 ? travel : -travel, end: Offset.zero);
      body = ClipRect(
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: reduced ? 1.0 : 0.0, end: 1.0),
          duration: reduced ? Duration.zero : TRMotion.slow,
          curve: TRMotion.easeOut,
          builder: (_, value, child) => reduced
              ? child!
              : SlideTransition(
                  position: AlwaysStoppedAnimation(slide.transform(value)),
                  child: Opacity(opacity: value, child: child),
                ),
          child: body,
        ),
      );
    }
    if (gallery != null && !image) {
      var distance = 0.0;
      body = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => distance = 0,
        onHorizontalDragUpdate: (details) => distance += details.delta.dx,
        onHorizontalDragEnd: (_) => gallery.swipe(Offset(distance, 0)),
        child: Column(
          children: [
            Expanded(child: body),
            if (preview?.kind != FileKind.pdf) ViewerControls(gallery: gallery),
          ],
        ),
      );
    }
    if (immersive) {
      return TRFloatingPane(
        alwaysFloating: true,
        keepTitle: true,
        header: image && !controlsVisible ? const SizedBox.shrink() : header,
        body: body,
      );
    }
    return Column(
      children: [
        header,
        Expanded(child: body),
      ],
    );
  }
}
