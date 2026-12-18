import 'package:agent_app/src/l10n/localization.dart';
import 'package:flutter/foundation.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:window_manager/window_manager.dart' as wm;

/// Keep the router (including dialogs) below the desktop window controls.
class DesktopFrame extends StatefulWidget {
  const DesktopFrame({required this.child, super.key});

  final Widget child;

  @override
  State<DesktopFrame> createState() => _DesktopFrameState();
}

class _DesktopFrameState extends State<DesktopFrame> {
  wm.Window? _window;
  wm.ListenerId? _listener;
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
    window.titleBarStyle = wm.TitleBarStyle.hidden;
    window.isWindowControlButtonsVisible = false;
    _window = window;
    _listener = window.addListener((event) {
      if (mounted &&
          (event is wm.WindowMaximizedEvent ||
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
    final window = _window;
    if (window == null) return widget.child;
    return wm.DragToResizeArea(
      window: window,
      enableResizeEdges: _maximized || _fullscreen ? const [] : null,
      child: Column(
        children: [
          if (!_fullscreen)
            AgentTitleBar(
              maximized: _maximized,
              onMinimize: () => window.minimize(),
              onToggle: () => window.isMaximized ? window.unmaximize() : window.maximize(),
              // Request a normal close so TrayFeature can still veto it.
              onClose: () => window.close(),
            ),
          Expanded(child: widget.child),
        ],
      ),
    );
  }
}

class AgentTitleBar extends StatelessWidget {
  const AgentTitleBar({
    required this.maximized,
    required this.onMinimize,
    required this.onToggle,
    required this.onClose,
    super.key,
  });

  final bool maximized;
  final VoidCallback onMinimize;
  final VoidCallback onToggle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    Widget button(String label, IconData icon, VoidCallback action) => TRIconButton(
      label: label,
      icon: Icon(icon),
      appearance: TRAppearance.ghost,
      uiSize: TRUiSize.sm,
      onPressed: action,
    );
    return TRWindowFrameTitleBar(
      child: Row(
        children: [
          Expanded(
            child: wm.DragToMoveArea(
              child: const Align(
                alignment: Alignment.centerLeft,
                child: TRWindowFrameTitle(child: Text('AGENT', maxLines: 1, overflow: TextOverflow.ellipsis)),
              ),
            ),
          ),
          button(context.l10n.windowMinimize, LucideIcons.minus, onMinimize),
          wm.MaximizeButtonArea(
            child: maximized
                ? button(context.l10n.windowRestore, LucideIcons.copy, onToggle)
                : button(context.l10n.windowMaximize, LucideIcons.square, onToggle),
          ),
          button(context.l10n.windowClose, LucideIcons.x, onClose),
        ],
      ),
    );
  }
}
