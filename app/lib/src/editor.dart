import 'command_lane.dart';
import 'action_roles.dart';
import 'core_client.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'l10n/localization.dart';

/// One write per dialog. Button and IME share the same synchronous guard.
/// Never retain submitted values, register a retry or stringify transport
/// exceptions here. Field clearing is specific to the credential type.
mixin EditorSubmission<T extends StatefulWidget> on State<T>, CommandLane<T> {
  String? _submissionError;
  bool get submitting => commandBusy;
  String? get submissionError => _submissionError;
  void clearSubmissionError() {
    if (!submitting && _submissionError != null) setState(() => _submissionError = null);
  }

  String? validateSubmission() => null;
  Future<void> writeSubmission();
  void afterSubmission() {}

  Future<void> submit() async {
    if (!mounted || submitting || ModalRoute.of(context)?.isCurrent == false) return;
    final issue = validateSubmission();
    if (issue != null) {
      setState(() => _submissionError = issue);
      return;
    }
    await runCommand(() async {
      try {
        await writeSubmission();
        if (mounted && ModalRoute.of(context)?.isCurrent != false) Navigator.pop(context, true);
      } on ApiException catch (e) {
        _submissionError = e.message;
      } on Exception {
        if (mounted) _submissionError = context.l10n.errorResponse;
      } finally {
        if (mounted) afterSubmission();
      }
    }, onStart: () => _submissionError = null);
  }

  TRButton submitAction(String label) => TRButton(
    intent: AppAction.commit,
    loading: submitting,
    onPressed: submitting ? null : submit,
    child: Text(label),
  );
}

/// Compare against the opening values, not focus/selection or edit history.
class AppEditor extends StatelessWidget {
  const AppEditor({
    required this.title,
    required this.content,
    required this.primaryAction,
    this.fields = const {},
    this.changed = false,
    this.busy = false,
    this.onBack,
    super.key,
  });

  /// Returns to an earlier step of the same editor instead of closing it.
  /// System back, the header and the secondary button share this path.
  final VoidCallback? onBack;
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
        cancelLabel: onBack == null ? context.l10n.commonCancel : context.l10n.commonBack,
        confirmDiscard: switch (onBack) {
          final back? => () async {
            if (!dirty || await confirmDiscard(context)) back();
            return false;
          },
          null => dirty ? () => confirmDiscard(context) : null,
        },
      );
    },
  );
}

Future<bool> confirmDiscard(BuildContext context) =>
    confirmDanger(context, title: context.l10n.discardChanges, action: context.l10n.commonDiscard);

// Reject concurrent callers rather than sharing an approval Future: only the
// caller that opened the prompt may act on the result. Scope to the navigator
// used by showTRAlertDialog, not the process or an individual button.
final _confirming = Expando<bool>('pending confirmation');
Future<bool> confirmChange(
  BuildContext context, {
  required String title,
  required String action,
  String? description,
}) => _confirm(context, title: title, action: action, description: description, destructive: false);
Future<bool> confirmDanger(
  BuildContext context, {
  required String title,
  required String action,
  String? description,
}) => _confirm(context, title: title, action: action, description: description, destructive: true);
Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String action,
  required bool destructive,
  String? description,
}) async {
  if (!context.mounted) return false;
  final navigator = Navigator.of(context, rootNavigator: true);
  if (_confirming[navigator] == true) return false;
  _confirming[navigator] = true;
  var answered = false;
  void answer(BuildContext dialog, bool approved) {
    if (answered || !dialog.mounted || ModalRoute.isCurrentOf(dialog) != true) return;
    answered = true;
    Navigator.pop(dialog, approved);
  }

  try {
    final accepted = await showTRAlertDialog<bool>(
      context: context,
      builder: (c) => TRAlertDialog(
        title: Text(title),
        description: description == null ? null : Text(description),
        actions: [
          TRButton(
            appearance: AppAction.alternative,
            onPressed: () => answer(c, false),
            child: Text(c.l10n.commonCancel),
          ),
          TRButton(
            intent: destructive ? AppAction.destructive : AppAction.commit,
            onPressed: () => answer(c, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return accepted == true && context.mounted && ModalRoute.isCurrentOf(context) != false;
  } finally {
    _confirming[navigator] = null;
  }
}
