import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Whether Enter sends. On touch devices Enter inserts a line break and the
/// send button sends, which is what mobile users expect. On the web the
/// platform reflects the device, so a phone browser behaves like the app.
bool get enterSends => switch (defaultTargetPlatform) {
  TargetPlatform.android || TargetPlatform.iOS => false,
  _ => true,
};

/// The keyboard hint is useful on wide layouts only; on a narrow screen it
/// costs a line the transcript needs.
bool _showHint(BuildContext context) => enterSends && MediaQuery.sizeOf(context).width >= 600;

/// Multi-line message composer.
///
/// * Enter sends and Shift+Enter inserts a line break (hardware keyboards).
/// * Enter while an IME is composing (Korean, Japanese, ...) is left to the
///   IME so the composition is committed instead of sent half-typed.
class Composer extends StatefulWidget {
  const Composer({
    required this.onSend,
    required this.busy,
    this.controller,
    this.focusNode,
    this.enabled = true,
    super.key,
  });

  final ValueChanged<String> onSend;
  final bool busy;
  final bool enabled;
  final TextEditingController? controller;
  final FocusNode? focusNode;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  late final TextEditingController _controller = widget.controller ?? TextEditingController();
  late final FocusNode _focus = widget.focusNode ?? FocusNode();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    _focus.onKeyEvent = _onKey;
  }

  @override
  void dispose() {
    _controller.removeListener(_changed);
    if (widget.controller == null) _controller.dispose();
    if (widget.focusNode == null) _focus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  bool get _canSend => widget.enabled && !widget.busy && _controller.text.trim().isNotEmpty;

  void _send() {
    if (!_canSend) return;
    final text = _controller.text.trim();
    _controller.clear();
    widget.onSend(text);
    _focus.requestFocus();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !enterSends) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.enter && event.logicalKey != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed || _controller.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    _send();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final focused = _focus.hasFocus;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: TRSpacing.extraSmall,
      children: [
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (_) => setState(() {}),
          child: AnimatedContainer(
            duration: TRMotion.fast,
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: const BorderRadius.all(TRRadii.extraLarge),
              border: Border.all(color: focused ? colors.borderStrong : colors.border),
            ),
            // The send button and the field are both one control tall, so an
            // equal top, bottom and end inset centers the placeholder and
            // keeps the button evenly spaced from the frame on three sides.
            // The field's own inline padding supplies the start inset.
            padding: const EdgeInsetsDirectional.fromSTEB(
              TRSpacing.extraSmall,
              TRSpacing.small,
              TRSpacing.small,
              TRSpacing.small,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              spacing: TRSpacing.small,
              children: [
                Expanded(
                  child: TRTextField(
                    controller: _controller,
                    focusNode: _focus,
                    appearance: TRFieldAppearance.plain,
                    placeholder: 'Message AGENT',
                    enabled: widget.enabled,
                    minLines: 1,
                    maxLines: 8,
                    keyboardType: TextInputType.multiline,
                    textInputAction: enterSends ? TextInputAction.send : TextInputAction.newline,
                    onSubmitted: (_) => _send(),
                  ),
                ),
                TRIconButton(
                  label: 'Send',
                  intent: TRIntent.primary,
                  loading: widget.busy,
                  icon: const Icon(LucideIcons.arrowUp),
                  onPressed: _canSend ? _send : null,
                ),
              ],
            ),
          ),
        ),
        if (_showHint(context))
          const TRText(
            'Enter to send, Shift+Enter for a new line',
            variant: TRTextVariant.caption,
            color: TRTextColor.muted,
            align: TRTextAlign.center,
          ),
      ],
    );
  }
}
