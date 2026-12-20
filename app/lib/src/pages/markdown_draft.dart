import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../l10n/localization.dart';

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

  @override
  State<MarkdownDraft> createState() => _MarkdownDraftState();
}

class _MarkdownDraftState extends State<MarkdownDraft> {
  late bool preview = widget.initiallyPreview;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.medium,
    children: [
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TRToggleGroup(
          value: [preview ? 'preview' : 'edit'],
          onValueChange: (values) {
            if (values.isNotEmpty) setState(() => preview = values.single == 'preview');
          },
          children: [
            TRToggle(value: 'edit', child: Text(context.l10n.commonEdit)),
            TRToggle(value: 'preview', child: Text(context.l10n.commonPreview)),
          ],
        ),
      ),
      if (!preview)
        TRTextarea(
          enabled: widget.enabled,
          controller: widget.controller,
          minLines: widget.minLines,
          placeholder: widget.placeholder,
        )
      else if (widget.controller.text.trim().isEmpty)
        TRText(widget.placeholder)
      else
        SelectionArea(child: ChatMarkdown(widget.controller.text)),
    ],
  );
}
