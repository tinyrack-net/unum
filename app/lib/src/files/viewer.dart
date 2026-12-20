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
export 'source.dart';
export 'actions.dart';

void viewFile(BuildContext context, FileSource file) {
  showWorkspacePanel(
    context,
    (close, toggle, expanded) =>
        _Viewer(key: ObjectKey(file), file: file, close: close, toggle: toggle, expanded: expanded),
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
  const _Viewer({required this.file, required this.close, this.toggle, this.expanded = false, super.key});
  final FileSource file;
  final VoidCallback close;
  final VoidCallback? toggle;
  final bool expanded;
  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late Future<Preview> future = loadPreview(widget.file);
  bool busy = false;
  @override
  Widget build(BuildContext context) => FutureBuilder<Preview>(
    future: future,
    builder: (context, snapshot) {
      final file = widget.file;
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
      final header = TRPaneHeader(
        divider: false,
        leadingAlignment: TRPaneHeaderLeadingAlignment.box,
        leading: Icon(icon, color: tint),
        title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        description: details.isEmpty ? null : Text(details, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (widget.toggle != null)
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: widget.expanded ? l.viewerRestore : l.viewerExpand,
              icon: Icon(widget.expanded ? LucideIcons.minimize : LucideIcons.maximize),
              onPressed: widget.toggle,
            ),
          if (external)
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: l.viewerOpen,
              icon: const Icon(LucideIcons.externalLink),
              onPressed: busy ? null : () => save(true),
            ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: saveLabel,
            icon: Icon(mobileShare ? LucideIcons.share : LucideIcons.download),
            onPressed: busy || !file.canExport ? null : () => save(),
          ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.windowClose,
            icon: const Icon(LucideIcons.x),
            onPressed: widget.close,
          ),
        ],
      );
      final body = ColoredBox(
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
            : PreviewBody(preview: preview),
      );
      if (preview?.kind == FileKind.image || preview?.kind == FileKind.video) {
        return TRFloatingPane(alwaysFloating: true, header: header, body: body);
      }
      return Column(
        children: [
          header,
          Expanded(child: body),
        ],
      );
    },
  );
}
