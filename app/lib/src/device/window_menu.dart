import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/localization.dart';

// The title bar and router are siblings. Keep the binding local to this app
// (including demo sessions), and resolve commands only when opening a menu.
enum WindowSection { file, view, help }

typedef WindowCommand = ({String label, SingleActivator? shortcut, VoidCallback? run});
typedef WindowCommands = List<WindowCommand> Function(WindowSection section);

class WindowMenuScope extends InheritedWidget {
  const WindowMenuScope({required this.commands, required super.child, super.key});

  final WindowMenuController commands;

  static WindowMenuController? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WindowMenuScope>()?.commands;

  @override
  bool updateShouldNotify(WindowMenuScope oldWidget) => oldWidget.commands != commands;
}

class WindowMenuController {
  WindowCommands? read;
}

List<Widget> windowMenus(
  BuildContext context, {
  required VoidCallback onMinimize,
  required VoidCallback onToggle,
  required VoidCallback onClose,
  required bool maximized,
}) {
  final l = context.l10n;
  final commands = WindowMenuScope.of(context);
  Widget section(String label, WindowSection section, {List<Widget> extra = const []}) => SubmenuButton(
    menuChildren: [
      Builder(
        builder: (_) {
          final actions = commands?.read?.call(section) ?? const <WindowCommand>[];
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final action in actions)
                MenuItemButton(shortcut: action.shortcut, onPressed: action.run, child: Text(action.label)),
              ...extra,
            ],
          );
        },
      ),
    ],
    child: Text(label),
  );
  return [
    section(
      l.windowMenuFile,
      WindowSection.file,
      extra: [MenuItemButton(onPressed: onClose, child: Text(l.windowClose))],
    ),
    SubmenuButton(
      menuChildren: [const TextFieldTapRegion(child: _EditItems())],
      child: Text(l.windowMenuEdit),
    ),
    section(l.windowMenuView, WindowSection.view),
    SubmenuButton(
      menuChildren: [
        MenuItemButton(onPressed: onMinimize, child: Text(l.windowMinimize)),
        MenuItemButton(onPressed: onToggle, child: Text(maximized ? l.windowRestore : l.windowMaximize)),
      ],
      child: Text(l.windowMenuWindow),
    ),
    section(l.windowMenuHelp, WindowSection.help),
  ];
}

class _EditItems extends StatelessWidget {
  const _EditItems();
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final m = MaterialLocalizations.of(context);
    const cause = SelectionChangedCause.keyboard;
    final target = FocusManager.instance.primaryFocus;
    final source = target?.context;
    final editor = source?.findAncestorStateOfType<EditableTextState>();
    Widget edit(
      String label,
      LogicalKeyboardKey key,
      Intent intent, {
      bool shift = false,
      bool enabled = true,
    }) {
      final handler = enabled && source != null ? Actions.handler(source, intent) : null;
      return MenuItemButton(
        shortcut: SingleActivator(key, control: true, shift: shift),
        onPressed: handler == null
            ? null
            : () {
                if (source?.mounted != true || target?.canRequestFocus != true) return;
                target!.requestFocus();
                handler();
              },
        child: Text(label),
      );
    }

    final writable = editor?.widget.readOnly != true;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        edit(l.editorUndo, LogicalKeyboardKey.keyZ, const UndoTextIntent(cause), enabled: writable),
        edit(
          l.editorRedo,
          LogicalKeyboardKey.keyZ,
          const RedoTextIntent(cause),
          shift: true,
          enabled: writable,
        ),
        edit(
          m.cutButtonLabel,
          LogicalKeyboardKey.keyX,
          const CopySelectionTextIntent.cut(cause),
          enabled: editor?.cutEnabled ?? true,
        ),
        edit(
          m.copyButtonLabel,
          LogicalKeyboardKey.keyC,
          CopySelectionTextIntent.copy,
          enabled: editor?.copyEnabled ?? true,
        ),
        edit(m.pasteButtonLabel, LogicalKeyboardKey.keyV, const PasteTextIntent(cause), enabled: writable),
        edit(
          m.selectAllButtonLabel,
          LogicalKeyboardKey.keyA,
          const SelectAllTextIntent(cause),
          enabled: editor?.selectAllEnabled ?? true,
        ),
      ],
    );
  }
}
