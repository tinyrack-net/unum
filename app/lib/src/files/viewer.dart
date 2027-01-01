import '../ui_policy.dart';
import '../product_layout.dart' show AppGap;
import '../action_roles.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../session.dart';
import '../pages/home_shell.dart' show DrawerSwipeBlock;
import '../live_resources.dart';
import '../l10n/localization.dart';
import 'actions.dart';
import 'gallery_motion.dart';
import 'source.dart';
import 'preview.dart';
import 'renderers.dart';
import 'viewer_controls.dart';
import 'viewer_info.dart';
export 'source.dart';
export 'actions.dart';

// Resolve the current draft on demand: a viewer can outlive a composer state.
typedef ViewerAttach = ValueChanged<ChatAttachment>? Function(String conversation);
typedef TimelineGallery = ({FileQuery search, String? cursor, int total});
typedef _GalleryOrigin = ({AppSession session, String conversation, ViewerAttach? attach});

class ConversationGallery extends InheritedWidget {
  const ConversationGallery({
    required this.session,
    required this.conversation,
    required this.attachments,
    this.attach,
    required super.child,
    super.key,
  });
  final AppSession session;
  final ViewerAttach? attach;
  final String? conversation;
  final Iterable<ChatAttachment> Function() attachments;
  @override
  bool updateShouldNotify(ConversationGallery oldWidget) => false;

  static void open(BuildContext context, FileSource file, List<FileSource> fallback) {
    final scope = context.getInheritedWidgetOfExactType<ConversationGallery>();
    if (scope == null) return viewFile(context, file, gallery: fallback);
    final id = scope.conversation;
    // The transcript may be paged. Keep its usable files for offline navigation
    // while the selected window loads, even across separate message grids.
    final selected = file.attachmentInfo!.file.id;
    final sources = <String, FileSource>{};
    for (final item in scope.attachments()) {
      if (item.removal == null) {
        sources[item.id] = item.id == selected ? file : FileSource.attachment(scope.session.api, item);
      }
    }
    sources[selected] = file;
    if (id == null) return viewFile(context, file, gallery: sources.values.toList());
    final origin = (session: scope.session, conversation: id, attach: scope.attach);
    final files = sources.values.toList();
    final index = files.indexOf(file);
    showWorkspacePanel(context, _filePanel(files, index, origin), bookmark: _bookmark(files, index, origin));
  }
}

void viewFile(BuildContext context, FileSource file, {List<FileSource>? gallery, TimelineGallery? timeline}) {
  final index = gallery?.indexWhere((item) => identical(item, file)) ?? -1;
  final files = index < 0 ? [file] : List<FileSource>.unmodifiable(gallery!);
  final selected = index < 0 ? 0 : index;
  showWorkspacePanel(
    context,
    _filePanel(files, selected, null, timeline),
    bookmark: timeline == null ? _bookmark(files, selected) : null,
  );
}

WorkspacePanel _filePanel(
  List<FileSource> files,
  int index, [
  _GalleryOrigin? origin,
  TimelineGallery? timeline,
]) {
  final key = UniqueKey();
  return (close, toggle, expanded) => _Viewer(
    key: key,
    origin: origin,
    timeline: timeline,
    files: files,
    initialIndex: index,
    close: close,
    toggle: toggle,
    expanded: expanded,
  );
}

Map<String, dynamic>? _bookmark(List<FileSource> files, int index, [_GalleryOrigin? origin]) {
  final selected = files[index].attachmentInfo?.file;
  if (selected == null) return null;
  return {
    'selected': selected.id,
    'conversation': ?origin?.conversation,
    'files': [
      for (final source in origin == null ? files : [files[index]])
        if (source.attachmentInfo?.file case final file?)
          {
            'id': file.id,
            'name': file.name,
            'mime': file.mime,
            'size': file.size,
            'width': ?file.width,
            'height': ?file.height,
            'removal': ?file.removal,
          },
    ],
  };
}

WorkspacePanel restoreFilePanel(AppSession session, Map<String, dynamic> data, {ViewerAttach? attach}) {
  final files = [
    for (final item in data['files'] as List)
      FileSource.attachment(session.api, ChatAttachment.fromJson(item as Map<String, dynamic>)),
  ];
  final index = files.indexWhere((f) => f.attachmentInfo!.file.id == data['selected']);
  if (index < 0) throw const FormatException();
  final conversation = data['conversation'] as String?;
  return _filePanel(
    files,
    index,
    conversation == null ? null : (session: session, conversation: conversation, attach: attach),
  );
}

void updateWorkspacePanel(BuildContext context, Map<String, dynamic>? bookmark) {
  context.findAncestorStateOfType<_FileWorkspaceState>()?.remember(bookmark);
}

typedef WorkspacePanel = Widget Function(VoidCallback close, VoidCallback? toggle, bool expanded);

void showWorkspacePanel(BuildContext context, WorkspacePanel buildPanel, {Map<String, dynamic>? bookmark}) {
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
    host.open(buildPanel, bookmark);
    return;
  }
  Navigator.of(context).push(
    PageRouteBuilder<void>(
      pageBuilder: (context, _, _) =>
          TRSurface.page(child: SafeArea(child: buildPanel(() => Navigator.pop(context), null, true))),
    ),
  );
}

/// Keeps the conversation mounted across resize, full-screen and back.
class FileWorkspace extends StatefulWidget {
  const FileWorkspace({required this.child, this.saved, this.restore, this.onSave, super.key});
  final Map<String, dynamic>? saved;
  final WorkspacePanel Function(Map<String, dynamic>)? restore;
  final ValueChanged<Map<String, dynamic>?>? onSave;
  final Widget child;
  @override
  State<FileWorkspace> createState() => _FileWorkspaceState();
}

class _FileWorkspaceState extends State<FileWorkspace> {
  // Keys the chat beside a viewer leaves unhandled.
  FocusOnKeyEventCallback? panelKeys;
  final chat = GlobalKey();
  final panel = GlobalKey();
  WorkspacePanel? current;
  double ratio = .52;
  bool expanded = false;
  bool initialized = false;
  Map<String, dynamic>? bookmark;
  void remember(Map<String, dynamic>? value) {
    bookmark = value;
    if (initialized) {
      widget.onSave?.call(value == null ? null : {...value, 'ratio': ratio, 'expanded': expanded});
    }
  }

  void open(WorkspacePanel? file, [Map<String, dynamic>? value]) {
    setState(() {
      current = file;
      expanded = false;
    });
    remember(value);
  }

  void restore() {
    final data = widget.saved;
    if (data == null || widget.restore == null) return;
    try {
      final fraction = (data['ratio'] as num).toDouble();
      if (!(fraction > 0 && fraction < 1)) return;
      current = widget.restore!(data);
      ratio = fraction;
      expanded = data['expanded'] == true;
      bookmark = data;
    } on Object {
      // An incompatible bookmark should not block the conversation.
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final content = KeyedSubtree(key: chat, child: widget.child);
      final wide =
          !AppUiPolicy.of(context).singleWorkspace &&
          TRAdaptiveWidthClass.fromWidth(box.maxWidth).index >= TRAdaptiveWidthClass.expanded.index;
      if (!initialized && wide && current == null) {
        initialized = true;
        restore();
      }
      final file = current;
      if (file == null) return content;
      void close() => open(null);
      final viewer = DrawerSwipeBlock(
        key: panel,
        child: file(
          close,
          wide
              ? () {
                  setState(() => expanded = !expanded);
                  remember(bookmark);
                }
              : null,
          expanded,
        ),
      );
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) close();
        },
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
          // A scope keeps focus inside the workspace when the composer blurs
          // or full screen hides the chat, so the viewer still gets its keys.
          child: FocusScope(
            autofocus: true,
            onKeyEvent: (node, event) => panelKeys?.call(node, event) ?? KeyEventResult.ignored,
            child: wide && !expanded
                ? TRSplitView(
                    first: content,
                    second: viewer,
                    ratio: ratio,
                    minFirstExtent: 360,
                    minSecondExtent: 360,
                    separatorLabel: context.l10n.viewerResize,
                    onRatioChanged: (v) {
                      setState(() => ratio = v);
                      remember(bookmark);
                    },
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
    required this.origin,
    required this.timeline,
    required this.initialIndex,
    required this.close,
    this.toggle,
    this.expanded = false,
    super.key,
  });
  final List<FileSource> files;
  final _GalleryOrigin? origin;
  final TimelineGallery? timeline;
  final int initialIndex;
  final VoidCallback close;
  final VoidCallback? toggle;
  final bool expanded;
  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> with SingleTickerProviderStateMixin, LiveResources {
  late final files = widget.files.toList();
  late int index = widget.initialIndex;
  FileSource get file => files[index];
  // Navigation starts the read before FutureBuilder subscribes on the next
  // frame. A fast failure must reach the error panel, not the uncaught zone.
  Future<Preview> _preview(FileSource source) {
    final result = loadPreview(source);
    result.ignore();
    return result;
  }

  late Future<Preview> future = _preview(file);
  FileExport? pendingExport;
  bool get busy => pendingExport != null;
  bool controlsVisible = true;
  Preview? current;
  late final motion = GalleryMotion(this, files, select);
  final focus = FocusNode();
  bool modelMenuOpen = false;
  _FileWorkspaceState? host;

  // Handle arrows at both ends too: otherwise directional traversal moves
  // focus out of the viewer. Text fields keep them for the caret.
  KeyEventResult _key(FocusNode _, KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final back = const SingleActivator(LogicalKeyboardKey.arrowLeft).accepts(event, keys);
    final forward = const SingleActivator(LogicalKeyboardKey.arrowRight).accepts(event, keys);
    if (files.length < 2 || !(back || forward)) return KeyEventResult.ignored;
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused?.widget is EditableText || focused?.findAncestorWidgetOfExactType<EditableText>() != null) {
      return KeyEventResult.ignored;
    }
    _step(back ? -1 : 1);
    return KeyEventResult.handled;
  }

  void _step(int by) {
    final target = index + by;
    if (target >= 0 && target < files.length) motion.select(index, target, current);
  }

  // A menu trigger keeps focus after its menu closes and turns arrows into
  // traversal before they reach [_key]. An open menu still owns them.
  void _traverse(DirectionalFocusIntent intent) {
    final focused = FocusManager.instance.primaryFocus?.context;
    final by = switch (intent.direction) {
      TraversalDirection.left => -1,
      TraversalDirection.right => 1,
      _ => 0,
    };
    if (by == 0 || files.length < 2 || (focused != null && MenuController.maybeIsOpenOf(focused) == true)) {
      DirectionalFocusAction().invoke(intent);
    } else {
      _step(by);
    }
  }

  @override
  void initState() {
    super.initState();
    host = context.findAncestorStateOfType<_FileWorkspaceState>()?..panelKeys = _key;
    // On web the activating attachment can regain focus when semantics update.
    // Request it after the viewer has actually joined the focus tree.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !focus.hasFocus) focus.requestFocus();
    });
    prepare();
    if (widget.origin case final origin?) {
      retryGallery = watchResources(
        origin.session,
        {'gallery', 'gallery:${origin.conversation}'},
        refresh,
        initialRead: true,
      );
    }
  }

  late final VoidCallback retryGallery;
  bool galleryFailed = false;
  bool initialRead = true;
  bool paging = false, refreshing = false;
  String? before;
  late String? after = widget.timeline?.cursor;
  int start = 0;
  late int total = widget.timeline?.total ?? files.length;
  int revision = 0;
  bool? failedDirection;

  Future<void> refresh() async {
    final origin = widget.origin!;
    final api = origin.session.api;
    final selected = file;
    revision++;
    paging = false;
    refreshing = true;
    final GalleryPage page;
    try {
      final queries = origin.session.queries;
      final key = queries.conversationFiles(
        origin.conversation,
        selected.attachmentInfo!.file.id,
        initial: initialRead,
      );
      // Never let a cache hit hide a newly arrived file. Reconnects, manual
      // retries and live changes always revalidate, even within the TTL.
      final first = initialRead;
      final cached = first ? queries.peek(key) : null;
      initialRead = false;
      final known = cached?.items.map((item) => item.id).toSet();
      final missing = known != null && files.any((f) => !known.contains(f.attachmentInfo!.file.id));
      page = first && !missing
          ? await queries.fetch(key, staleTime: const Duration(minutes: 1))
          : await queries.fresh(key);
    } on Exception {
      failedDirection = null;
      if (mounted && !galleryFailed) setState(() => galleryFailed = true);
      rethrow;
    } finally {
      refreshing = false;
    }
    if (!mounted) return;
    if (!identical(selected, file)) {
      retryGallery();
      return;
    }
    setState(() {
      galleryFailed = false;
      before = page.previousCursor;
      after = page.nextCursor;
      start = page.start;
      total = page.total;
    });
    final items = page.items;
    final old = {for (final source in files) source.attachmentInfo!.file.id: source};
    final next = <FileSource>[];
    final seen = <String>{};
    for (final item in items) {
      if (item.removal == null && seen.add(item.id)) {
        next.add(old[item.id] ?? FileSource.attachment(api, item));
      }
    }
    if (listEquals(next, files)) {
      prepare();
      return;
    }
    if (next.isEmpty) {
      widget.close();
      return;
    }
    final retained = next.indexOf(file);
    setState(() {
      motion.replace(next);
      index = retained < 0 ? index.clamp(0, files.length - 1) : retained;
      if (retained < 0) {
        current = null;
        future = _preview(file);
        controlsVisible = true;
      }
    });
    if (retained < 0) updateWorkspacePanel(context, _bookmark(files, index, origin));
    prepare();
  }

  // Only extend the edge approached by navigation. Keep the selected source
  // and preview future alive; prepends shift local indices, not the readout.
  Future<void> extend(bool backwards) async {
    final cursor = backwards ? before : after;
    if (cursor == null || paging || refreshing || galleryFailed) return;
    final version = revision;
    paging = true;
    final api = file.attachmentInfo!.api;
    try {
      final List<FileSource> extra;
      final String? continuation;
      final int count;
      if (widget.origin case final origin?) {
        final page = await api.conversationFiles(origin.conversation, cursor: cursor);
        continuation = backwards ? page.previousCursor : page.nextCursor;
        count = page.total;
        extra = [
          for (final item in page.items)
            if (item.removal == null) FileSource.attachment(api, item),
        ];
      } else {
        final page = await api.filePage(search: widget.timeline!.search, cursor: cursor);
        continuation = page.nextCursor;
        count = page.matches ?? total;
        extra = [for (final t in page.transfers) FileSource.attachment(api, t.file, transfer: t)];
      }
      if (!mounted || version != revision) return;
      setState(() {
        total = count;
        if (backwards) {
          before = continuation;
          start = (start - extra.length).clamp(0, start);
          index += extra.length;
          motion.replace([...extra, ...files]);
        } else {
          after = continuation;
          files.addAll(extra);
        }
      });
      prepare();
    } on Exception catch (e) {
      if (!mounted || version != revision) return;
      failedDirection = backwards;
      setState(() => galleryFailed = true);
      if (e is ApiException && e.unauthorized) await widget.origin?.session.unauthorized();
    } finally {
      if (version == revision) paging = false;
    }
  }

  void retry() {
    if (failedDirection case final direction?) {
      setState(() => galleryFailed = false);
      extend(direction);
    } else {
      retryGallery();
    }
  }

  void prepare() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      motion.prepare(index);
      if (index < 4 && before != null) {
        extend(true);
      } else if (index + 4 >= files.length && after != null) {
        extend(false);
      }
    });
  }

  @override
  void dispose() {
    if (host?.panelKeys == _key) host!.panelKeys = null;
    motion.dispose();
    focus.dispose();
    super.dispose();
  }

  void select(int target) {
    focus.requestFocus();
    if (target == index) return;
    setState(() {
      controlsVisible = true;
      modelMenuOpen = false;
      current = null;
      index = target;
      future = _preview(file);
    });
    if (widget.timeline == null) updateWorkspacePanel(context, _bookmark(files, target, widget.origin));
    prepare();
  }

  @override
  Widget build(BuildContext context) {
    motion.reduced = MediaQuery.disableAnimationsOf(context);
    final gallery = files.length > 1
        ? ViewerGallery(
            index,
            files.length,
            (target) => motion.select(index, target, current),
            motion: motion,
            start: start,
            total: total,
          )
        : null;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.close},
      child: Focus(
        focusNode: focus,
        onKeyEvent: _key,
        // Clicking anywhere in the viewer takes focus back from the chat.
        child: Actions(
          actions: {
            DirectionalFocusIntent: CallbackAction<DirectionalFocusIntent>(
              onInvoke: (intent) => _traverse(intent),
            ),
          },
          child: Listener(
            onPointerDown: (_) {
              if (!focus.hasFocus) focus.requestFocus();
            },
            // Hidden bars keep their layout but ignore pointers. Catch taps in
            // those gaps while leaving image gestures to the canvas.
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: controlsVisible ? null : () => setState(() => controlsVisible = true),
              child: FutureBuilder<Preview>(
                // A new snapshot must not retain the previous file's bytes or player.
                key: ObjectKey(future),
                future: future,
                builder: (context, snapshot) =>
                    LayoutBuilder(builder: (context, box) => panel(context, snapshot, gallery, box.maxWidth)),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget panel(
    BuildContext context,
    AsyncSnapshot<Preview> snapshot,
    ViewerGallery? gallery,
    double paneWidth,
  ) {
    final file = this.file;
    final preview = current = snapshot.data;
    final l = context.l10n;
    final external = file.canExport && !kIsWeb && canHandOff(file.name);
    Future<void> save([FileExport action = FileExport.download]) async {
      if (busy || !mounted || file != this.file) return;
      setState(() => pendingExport = action);
      try {
        await exportFile(context, file, action: action, original: preview?.original);
      } finally {
        if (mounted) setState(() => pendingExport = null);
      }
    }

    final saveLabel = mobileShare ? l.viewerShare : l.chatDownload;
    final saveIcon = mobileShare ? LucideIcons.share : LucideIcons.download;
    final saving = pendingExport == FileExport.download;
    final error = snapshot.error;
    final colors = context.tinyrackTheme;
    final icon = switch (preview?.kind) {
      FileKind.image || FileKind.svg => LucideIcons.fileImage,
      FileKind.model => LucideIcons.box,
      FileKind.table => LucideIcons.fileSpreadsheet,
      FileKind.pdf => LucideIcons.fileText,
      FileKind.audio => LucideIcons.audioLines,
      FileKind.video => LucideIcons.fileVideoCamera,
      FileKind.archive => LucideIcons.fileArchive,
      FileKind.code || FileKind.json || FileKind.html => LucideIcons.fileCode,
      _ => LucideIcons.fileText,
    };
    final image =
        preview?.kind == FileKind.image ||
        (gallery != null && preview == null && error == null && motion.raster(file));
    // A split viewer can be compact even on a wide desktop. Type and size
    // remain available in File info without changing the header height.
    final compact = TRAdaptiveWidthClass.fromWidth(paneWidth) == TRAdaptiveWidthClass.compact;
    final actions = <TRPaneAction>[
      if (galleryFailed)
        TRPaneAction(iconOnly: true, label: l.routerRetry, icon: LucideIcons.refreshCw, onPressed: retry),
      if (widget.toggle != null)
        TRPaneAction(
          iconOnly: true,
          label: widget.expanded ? l.viewerRestore : l.viewerExpand,
          icon: widget.expanded ? LucideIcons.minimize : LucideIcons.maximize,
          onPressed: widget.toggle,
        ),
      if (androidDownload && file.canExport)
        TRPaneAction(
          iconOnly: true,
          label: l.viewerShare,
          icon: LucideIcons.share,
          loading: pendingExport == FileExport.share,
          onPressed: busy ? null : () => save(FileExport.share),
        ),
      TRPaneAction(
        iconOnly: true,
        label: l.viewerFileInfo,
        icon: LucideIcons.info,
        onPressed: () async {
          final open = await showViewerInfo(
            context,
            file,
            future,
            canOpen: compact && !androidDownload && external && !busy,
          );
          if (open && context.mounted) await save(FileExport.open);
        },
      ),
      if ((!compact || androidDownload) && external)
        TRPaneAction(
          iconOnly: true,
          label: l.viewerOpen,
          icon: LucideIcons.externalLink,
          loading: pendingExport == FileExport.open,
          onPressed: busy ? null : () => save(FileExport.open),
        ),
      if (file.canExport)
        TRPaneAction(
          iconOnly: true,
          label: saveLabel,
          icon: saveIcon,
          loading: saving,
          onPressed: busy ? null : () => save(),
        ),
      if (!compact)
        TRPaneAction(iconOnly: true, label: l.windowClose, icon: LucideIcons.x, onPressed: widget.close),
    ];
    // The web model owns a real iframe. Use an explicit menu so its lifetime
    // (including keyboard and outside dismissal) can gate DOM input.
    final webModel = kIsWeb && preview?.kind == FileKind.model;
    final header = TRPaneHeader.standard(
      leadingAlignment: compact ? TRPaneHeaderLeadingAlignment.glyph : TRPaneHeaderLeadingAlignment.box,
      leading: compact
          ? TRPaneLeading.icon(label: l.windowClose, icon: LucideIcons.x, onPressed: widget.close)
          : TRPaneLeading.custom(Icon(icon, color: colors.textMuted)),
      title: TRPaneTitle.text(file.name),
      paneActions: webModel ? const [] : actions,
      trailing: webModel
          ? TRPaneTrailing.icons(
              TRMenu.icon(
                icon: saving ? const TRSpinner() : const Icon(LucideIcons.ellipsis),
                label: MaterialLocalizations.of(context).moreButtonTooltip,
                onOpen: () => setState(() => modelMenuOpen = true),
                onClose: () => setState(() => modelMenuOpen = false),
                menuChildren: [
                  for (final action in compact ? actions : actions.take(actions.length - 1))
                    TRMenuItem(
                      leadingIcon: Icon(action.icon),
                      onPressed: action.onPressed,
                      child: Text(action.label),
                    ),
                ],
              ),
              compact
                  ? null
                  : TRIconButton(
                      appearance: AppAction.auxiliary,
                      label: l.windowClose,
                      icon: const Icon(LucideIcons.x),
                      onPressed: widget.close,
                    ),
            )
          : null,
    );
    final origin = widget.origin;
    final attachment = file.attachmentInfo?.file;
    final attach = origin?.attach;
    final chrome = ViewerChrome(
      onAttach:
          origin != null &&
              attach != null &&
              attachment != null &&
              attachment.removal == null &&
              attach(origin.conversation) != null
          ? () {
              if (!mounted || file != this.file) return;
              final add = attach(origin.conversation);
              if (add == null) return;
              add(attachment);
              if (widget.toggle == null || widget.expanded) widget.close();
            }
          : null,
      header: header,
      gallery: gallery,
      visible: !image || controlsVisible,
      toggle: () => setState(() => controlsVisible = !controlsVisible),
    );
    Widget plain(Widget body) => ViewerScaffold(chrome: chrome, preview: preview, body: body);
    if (error != null) {
      return plain(
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AppGap.of(context).section,
            children: [
              Icon(LucideIcons.fileWarning, color: colors.textMuted),
              Text(switch (error) {
                ApiException(status: 404) => l.viewerDeleted,
                ApiException(status: 401 || 403) => l.viewerDenied,
                _ => l.coreDownloadFailed,
              }),
              TRButton(onPressed: () => setState(() => future = _preview(file)), child: Text(l.routerRetry)),
            ],
          ),
        ),
      );
    }
    if (preview == null) return plain(image ? motion.loading(index) : const Center(child: TRSpinner()));
    if (preview.kind == FileKind.unknown) {
      return plain(
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AppGap.of(context).group,
            children: [
              Icon(LucideIcons.fileQuestion, color: colors.textMuted, size: UnumSize.previewGlyph),
              Text(preview.unavailable == PreviewUnavailable.tooLarge ? l.viewerLarge : l.viewerUnsupported),
              if (external)
                TRButton(onPressed: busy ? null : () => save(FileExport.open), child: Text(l.viewerOpen)),
              if (file.canExport)
                TRButton(
                  intent: AppAction.commit,
                  leading: Icon(saveIcon),
                  loading: saving,
                  onPressed: busy ? null : () => save(),
                  child: Text(saveLabel),
                ),
            ],
          ),
        ),
      );
    }
    final body = PreviewBody(preview: preview, chrome: chrome);
    if (!webModel) return body;
    // A transparent DOM layer above the iframe lets Flutter receive the
    // pointer without navigating or rebuilding the model document.
    return Stack(
      fit: StackFit.expand,
      children: [
        body,
        if (modelMenuOpen || ModalRoute.isCurrentOf(context) == false)
          IgnorePointer(child: HtmlElementView.fromTagName(tagName: 'div')),
      ],
    );
  }
}
