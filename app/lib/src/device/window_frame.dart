import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:window_manager/window_manager.dart' as wm;

import '../l10n/localization.dart';
import '../shell_layout.dart';
import 'window_menu.dart';

/// Native macOS chrome shares the first pane header; other desktops use a separate row.
class DesktopFrame extends StatefulWidget {
  const DesktopFrame({required this.child, super.key});

  final Widget child;

  @override
  State<DesktopFrame> createState() => _DesktopFrameState();
}

class _DesktopFrameState extends State<DesktopFrame> {
  wm.Window? _window;
  wm.ListenerId? _listener;
  bool _active = true;
  bool _maximized = false;
  bool _fullscreen = false;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb &&
        const {
          TargetPlatform.windows,
          TargetPlatform.linux,
          TargetPlatform.macOS,
        }.contains(defaultTargetPlatform)) {
      // Win32 can dispatch another frame synchronously while changing the
      // title bar. Leave Flutter's draw callback before touching the window.
      WidgetsBinding.instance.addPostFrameCallback((_) => Future<void>(_attach));
    }
  }

  void _attach() {
    if (!mounted) return;
    final window = wm.WindowManager.instance.getCurrent();
    if (window == null) return; // Keep system decorations without a native window.
    if (!_mac) {
      window.titleBarStyle = wm.TitleBarStyle.hidden;
      window.isWindowControlButtonsVisible = false;
    }
    _window = window;
    _listener = window.addListener((event) {
      if (mounted &&
          (event is wm.WindowFocusedEvent ||
              event is wm.WindowBlurredEvent ||
              event is wm.WindowMaximizedEvent ||
              event is wm.WindowRestoredEvent ||
              event is wm.WindowEnteredFullScreenEvent ||
              event is wm.WindowExitedFullScreenEvent)) {
        _sync(window);
      }
    });
    _sync(window);
  }

  void _sync(wm.Window window) {
    setState(() {
      _active = window.isFocused;
      _maximized = window.isMaximized;
      _fullscreen = window.isFullScreen;
    });
  }

  @override
  void dispose() {
    if (_listener case final id?) _window?.removeListener(id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_mac) {
      final compact = TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width);
      // Narrow windows use a drawer; keep its close button and nested pages
      // below the system controls without remounting the navigator on resize.
      return _MacFrame(
        controls: !_fullscreen && !compact,
        child: Column(
          children: [
            if (compact && !_fullscreen)
              wm.DragToMoveArea(
                child: ColoredBox(
                  color: context.tinyrackTheme.surface,
                  child: SizedBox(height: TRPaneHeader.restingHeightOf(context), width: double.infinity),
                ),
              ),
            Expanded(child: widget.child),
          ],
        ),
      );
    }
    final window = _window;
    if (window == null) return widget.child;
    // MaterialApp.builder sits above the navigator. The application menu needs
    // its own full-window overlay so popups can extend over the route content.
    return Overlay.wrap(
      child: WindowResizeFrame(
        window: window,
        enabled: !_maximized && !_fullscreen,
        child: Column(
          children: [
            if (!_fullscreen)
              UnumTitleBar(
                maximized: _maximized,
                active: _active,
                onMinimize: () => window.minimize(),
                onToggle: () => window.isMaximized ? window.unmaximize() : window.maximize(),
                // Request a normal close so TrayFeature can still veto it.
                onClose: () => window.close(),
              ),
            if (!_fullscreen) const TRSeparator(variant: TRSeparatorVariant.muted),
            Expanded(child: widget.child),
          ],
        ),
      ),
    );
  }
}

/// Paint over the native handles without adding another hit target.
class WindowResizeFrame extends StatefulWidget {
  const WindowResizeFrame({super.key, this.window, required this.enabled, required this.child});
  final wm.Window? window;
  final bool enabled;
  final Widget child;

  @override
  State<WindowResizeFrame> createState() => _WindowResizeFrameState();
}

class _WindowResizeFrameState extends State<WindowResizeFrame> {
  static const _size = ShellLayout.resizeHandle;
  Alignment? _edge;

  @override
  void didUpdateWidget(WindowResizeFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _edge = null;
  }

  void _hover(Offset? point) {
    if (!widget.enabled) return;
    Alignment? edge;
    if (point != null) {
      final size = context.size!;
      double axis(double p, double length) => p < _size
          ? -1
          : p >= length - _size
          ? 1
          : 0;
      edge = Alignment(axis(point.dx, size.width), axis(point.dy, size.height));
      if (edge == Alignment.center) edge = null;
    }
    if (_edge != edge) setState(() => _edge = edge);
  }

  @override
  Widget build(BuildContext context) {
    final line = BorderSide(color: context.tinyrackTheme.primary, width: ShellLayout.resizeOutline);
    return MouseRegion(
      onEnter: (event) => _hover(event.localPosition),
      onHover: (event) => _hover(event.localPosition),
      onExit: (_) => _hover(null),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border(
            left: _edge?.x == -1 ? line : BorderSide.none,
            right: _edge?.x == 1 ? line : BorderSide.none,
            top: _edge?.y == -1 ? line : BorderSide.none,
            bottom: _edge?.y == 1 ? line : BorderSide.none,
          ),
        ),
        child: wm.DragToResizeArea(
          window: widget.window,
          resizeEdgeSize: _size,
          enableResizeEdges: widget.enabled ? null : const [],
          child: widget.child,
        ),
      ),
    );
  }
}

class UnumTitleBar extends StatelessWidget {
  const UnumTitleBar({
    required this.maximized,
    this.active = true,
    required this.onMinimize,
    required this.onToggle,
    required this.onClose,
    super.key,
  });

  final bool maximized;
  final bool active;
  final VoidCallback onMinimize;
  final VoidCallback onToggle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // Menu clicks must not dismiss the editor before Edit resolves its target.
    return TextFieldTapRegion(
      child: ColoredBox(
        color: context.tinyrackTheme.surfaceMuted,
        child: TRSurface.overlay(
          child: TRDesktopTitleBar(
            logo: Image.asset('assets/icons/app.png', semanticLabel: 'Unum'),
            menuLabel: l.windowMenu,
            menus: windowMenus(
              context,
              maximized: maximized,
              onMinimize: onMinimize,
              onToggle: onToggle,
              onClose: onClose,
            ),
            dragArea: wm.DragToMoveArea(child: const SizedBox.expand()),
            minimize: TRWindowControl(
              label: l.windowMinimize,
              action: TRWindowControlAction.minimize,
              active: active,
              onPressed: onMinimize,
            ),
            maximize: wm.MaximizeButtonArea(
              child: TRWindowControl(
                label: maximized ? l.windowRestore : l.windowMaximize,
                action: maximized ? TRWindowControlAction.restore : TRWindowControlAction.maximize,
                active: active,
                onPressed: onToggle,
              ),
            ),
            close: TRWindowControl(
              label: l.windowClose,
              action: TRWindowControlAction.close,
              active: active,
              onPressed: onClose,
            ),
          ),
        ),
      ),
    );
  }
}

bool get _mac => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

class _MacFrame extends InheritedWidget {
  const _MacFrame({required this.controls, required super.child});
  final bool controls;
  @override
  bool updateShouldNotify(_MacFrame oldWidget) => controls != oldWidget.controls;
}

/// Pin the header on macOS: scrolling content must not cross AppKit's buttons.
class WindowPane extends StatelessWidget {
  const WindowPane({
    required this.header,
    required this.body,
    this.keepTitle = true,
    this.titleSurface = false,
    this.scrollController,
    super.key,
  });
  final Widget header, body;
  final bool keepTitle, titleSurface;
  final ScrollController? scrollController;

  static bool integrated(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MacFrame>()?.controls ?? false;

  static Widget leading(Widget control, {required double paneWidth}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(width: ShellLayout.macLeadingSpace(paneWidth)),
      control,
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (!_mac) {
      return TRFloatingPane(
        header: header,
        body: body,
        keepTitle: keepTitle,
        titleSurface: titleSurface,
        scrollController: scrollController,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        wm.DragToMoveArea(child: header),
        Expanded(child: body),
      ],
    );
  }
}
