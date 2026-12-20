import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'file_drop_native.dart' if (dart.library.js_interop) 'file_drop_web.dart';

class ChatFileDrop extends StatefulWidget {
  const ChatFileDrop({
    super.key,
    required this.enabled,
    required this.conversation,
    required this.onFiles,
    required this.child,
  });
  final bool enabled;
  final (String?, String?) conversation;
  final Future<void> Function(List<XFile>) onFiles;
  final Widget child;

  @override
  State<ChatFileDrop> createState() => _ChatFileDropState();
}

class _ChatFileDropState extends State<ChatFileDrop> {
  bool _active = false;

  @override
  void didUpdateWidget(ChatFileDrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled || oldWidget.conversation != widget.conversation) _active = false;
  }

  bool _current = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _current = ModalRoute.isCurrentOf(context) ?? true;
    if (!_current) _active = false;
  }

  void _hover(bool inside) {
    if (_active != inside && mounted && widget.enabled) setState(() => _active = inside);
  }

  @override
  Widget build(BuildContext context) => FileTarget(
    enabled: widget.enabled && _current,
    hover: _hover,
    onFolder: () =>
        TRToast.show(context, message: context.l10n.chatDropFolder, variant: TRStatusVariant.danger),
    onFiles: widget.onFiles,
    child: TRDropOverlay(
      visible: _active && widget.enabled,
      label: context.l10n.chatDropFiles,
      description: context.l10n.chatDropDescription,
      child: widget.child,
    ),
  );
}
