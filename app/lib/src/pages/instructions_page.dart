import '../queries.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../editor.dart' show confirmDiscard;
import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../widgets.dart';

class InstructionsPage extends StatefulWidget {
  const InstructionsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<InstructionsPage> createState() => _InstructionsPageState();
}

class _InstructionsPageState extends State<InstructionsPage> {
  final controller = TextEditingController();
  CustomInstructions? saved;
  bool enabled = true, busy = false, confirmed = false;
  String? error;
  bool get dirty => saved != null && (saved!.content != controller.text || saved!.enabled != enabled);
  Future<bool> _leave() async {
    if (!dirty) return true;
    if (busy) return false;
    return confirmDiscard(context);
  }

  @override
  void initState() {
    super.initState();
    saved = widget.session.queries.peek(Queries.instructions);
    widget.session.confirmInstructionsExit = _leave;
    if (saved != null) restore();

    request();
  }

  @override
  void dispose() {
    if (widget.session.confirmInstructionsExit == _leave) widget.session.confirmInstructionsExit = null;
    controller.dispose();
    super.dispose();
  }

  void restore() {
    controller.text = saved!.content;
    enabled = saved!.enabled;
    error = null;
    confirmed = false;
  }

  Future<void> request([CustomInstructions? value]) async {
    setState(() {
      busy = true;
      error = null;
      confirmed = false;
    });
    try {
      final result = value == null
          ? await widget.session.queries.fetch(Queries.instructions)
          : await widget.session.queries.saveInstructions(value);
      if (!mounted) return;
      saved = result;
      restore();
      confirmed = value != null;
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else {
        error = e.message;
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> reset() async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.instructionsReset),
        description: Text(context.l10n.instructionsResetHint),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.instructionsReset),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await request(const CustomInstructions());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final count = controller.text.runes.length;
    final invalid = count > CustomInstructions.limit;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(l.customInstructions),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            label: l.commonSave,
            intent: TRIntent.primary,
            onPressed: busy || invalid || !dirty
                ? null
                : () => request(CustomInstructions(enabled: enabled, content: controller.text)),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (saved == null && !busy) TRButton(onPressed: request, child: Text(l.routerRetry)),
        if (saved != null) ...[
          TRSettingsForm(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.instructionsEnable),
                description: Text(l.instructionsHint),
                checked: enabled,
                onChanged: busy
                    ? null
                    : (v) => setState(() {
                        enabled = v;
                        confirmed = false;
                      }),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.small,
                children: [
                  TRTextarea(
                    controller: controller,
                    enabled: !busy,
                    placeholder: l.instructionsExample,
                    minLines: 8,
                    onChanged: (_) => setState(() => confirmed = false),
                  ),
                  TRText('$count / ${CustomInstructions.limit}', color: TRTextColor.muted),
                  if (invalid) ErrorAlert(l.instructionsLimit),
                ],
              ),
            ],
          ),
          Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: busy || !dirty ? null : () => setState(restore),
                child: Text(l.commonCancel),
              ),
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: busy || (controller.text.isEmpty && enabled) ? null : reset,
                child: Text(l.instructionsReset),
              ),
            ],
          ),
          if (confirmed) TRText(l.instructionsSaved),
        ],
      ],
    );
  }
}
