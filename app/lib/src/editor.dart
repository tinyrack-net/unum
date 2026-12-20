import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'l10n/localization.dart';

/// Compare against the opening values, not focus/selection or edit history.
class AppEditor extends StatelessWidget {
  const AppEditor({
    required this.title,
    required this.content,
    required this.primaryAction,
    this.fields = const {},
    this.changed = false,
    this.busy = false,
    super.key,
  });
  final Widget title, content, primaryAction;
  final Map<TextEditingController, String> fields;
  final bool changed, busy;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(fields.keys.toList()),
    builder: (context, _) {
      final dirty = changed || fields.entries.any((e) => e.key.text != e.value);
      return TREditor(
        title: title,
        content: AbsorbPointer(
          absorbing: busy,
          child: ExcludeFocus(excluding: busy, child: content),
        ),
        primaryAction: primaryAction,
        busy: busy,
        cancelLabel: context.l10n.commonCancel,
        confirmDiscard: dirty ? () => confirmDiscard(context) : null,
      );
    },
  );
}

Future<bool> confirmDiscard(BuildContext context) async =>
    await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.discardChanges),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDiscard),
          ),
        ],
      ),
    ) ??
    false;
