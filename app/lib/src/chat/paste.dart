import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'attachments.dart';
import 'paste_native.dart' if (dart.library.js_interop) 'paste_web.dart' as platform;

/// Keep one paste owner for this editor. Never inspect clipboard contents on focus.
class ChatPaste extends StatefulWidget {
  const ChatPaste({
    super.key,
    required this.draft,
    required this.focus,
    required this.controller,
    required this.builder,
  });
  final DraftAttachments? draft;
  final FocusNode focus;
  final TextEditingController controller;
  final Widget Function(EditableTextContextMenuBuilder?, ContentInsertionConfiguration?) builder;

  @override
  State<ChatPaste> createState() => _ChatPasteState();
}

class _ChatPasteState extends State<ChatPaste> {
  DraftAttachments? get _target => mounted && widget.focus.hasPrimaryFocus ? widget.draft : null;
  late final VoidCallback _unsubscribe;

  @override
  void initState() {
    super.initState();
    _unsubscribe = platform.listen(() => _target);
  }

  @override
  void dispose() {
    _unsubscribe();
    super.dispose();
  }

  void _paste({bool plain = false}) {
    final draft = _target;
    if (draft == null) return;
    unawaited(
      draft.readPaste(() async {
        if (!plain) {
          final files = await platform.readFiles();
          if (_target != draft) return [];
          if (files.isNotEmpty) return files;
        }
        final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (_target != draft || text == null || text.isEmpty) return [];
        final value = widget.controller.value;
        final selection = value.selection;
        if (selection.isValid) {
          widget.controller.value = value
              .replaced(selection, text)
              .copyWith(
                selection: TextSelection.collapsed(offset: selection.start + text.length),
                composing: TextRange.empty,
              );
        }
        return [];
      }),
    );
  }

  Widget _menu(BuildContext context, EditableTextState state) {
    // Flutter hides Paste for image-only clipboards (no plain text).
    final items = state.contextMenuButtonItems.toList();
    final index = items.indexWhere((item) => item.kind == ContextMenuButtonKind.paste);
    final paste = ContextMenuButtonItem(
      kind: ContextMenuButtonKind.paste,
      onPressed: () {
        state.hideToolbar();
        _paste();
      },
    );
    if (index < 0) {
      items.insert(0, paste);
    } else {
      items[index] = paste;
    }
    return AdaptiveTextSelectionToolbar.buttonItems(anchors: state.contextMenuAnchors, buttonItems: items);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || widget.draft == null) return widget.builder(null, null);
    final apple =
        defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    return CallbackShortcuts(
      bindings: {
        SingleActivator(LogicalKeyboardKey.keyV, meta: apple, control: !apple, includeRepeats: false): _paste,
        SingleActivator(
          LogicalKeyboardKey.keyV,
          meta: apple,
          control: !apple,
          shift: true,
          includeRepeats: false,
        ): () =>
            _paste(plain: true),
        if (!apple)
          const SingleActivator(LogicalKeyboardKey.insert, shift: true, includeRepeats: false): _paste,
      },
      child: widget.builder(
        _menu,
        ContentInsertionConfiguration(
          allowedMimeTypes: const ['image/png', 'image/jpeg', 'image/webp', 'image/gif'],
          onContentInserted: (content) {
            _target?.readPaste(() async {
              final data = content.data;
              if (data == null || data.isEmpty) throw const FormatException('Missing keyboard image');
              return [await platform.imageFile(data)];
            });
          },
        ),
      ),
    );
  }
}
