import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../l10n/localization.dart';
import '../loading.dart';

/// The form owns the raw draft, including while its editor is unmounted.
class MarkdownDraft extends StatefulWidget {
  const MarkdownDraft({
    required this.controller,
    required this.initiallyPreview,
    required this.minLines,
    required this.placeholder,
    this.enabled = true,
    super.key,
  });

  final TextEditingController controller;
  final bool initiallyPreview, enabled;
  final int minLines;
  final String placeholder;

  static Widget loading({required int minLines, required bool preview}) => _DraftLayout(
    preview: preview,
    body: LoadingField(lines: minLines),
  );

  @override
  State<MarkdownDraft> createState() => _MarkdownDraftState();
}

class _MarkdownDraftState extends State<MarkdownDraft> {
  late bool preview = widget.initiallyPreview;

  @override
  Widget build(BuildContext context) => _DraftLayout(
    preview: preview,
    onChange: (value) => setState(() => preview = value),
    body: !preview
        ? TRTextarea(
            enabled: widget.enabled,
            controller: widget.controller,
            minLines: widget.minLines,
            placeholder: widget.placeholder,
          )
        : widget.controller.text.trim().isEmpty
        ? TRText(widget.placeholder)
        : SelectionArea(child: ChatMarkdown(widget.controller.text)),
  );
}

class _DraftLayout extends StatelessWidget {
  const _DraftLayout({required this.preview, required this.body, this.onChange});
  final bool preview;
  final Widget body;
  final ValueChanged<bool>? onChange;

  @override
  Widget build(BuildContext context) {
    final toggle = TRToggleGroup(
      value: [preview ? 'preview' : 'edit'],
      onValueChange: (values) {
        if (values.isNotEmpty) onChange?.call(values.single == 'preview');
      },
      children: [
        TRToggle(value: 'edit', child: Text(context.l10n.commonEdit)),
        TRToggle(value: 'preview', child: Text(context.l10n.commonPreview)),
      ],
    );
    return TRFlowColumn.group(
      mainAxisSize: MainAxisSize.max,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: onChange == null ? LoadingSlot(toggle) : toggle,
        ),
        body,
      ],
    );
  }
}
