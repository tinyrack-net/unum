import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../loading.dart';
import '../widgets.dart';

class InstructionsPage extends StatefulWidget {
  const InstructionsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<InstructionsPage> createState() => _InstructionsPageState();
}

class _InstructionsPageState extends State<InstructionsPage>
    with SettingsAsyncAction, SettingsEditorController, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  final controller = TextEditingController();
  CustomInstructions? saved;
  bool enabled = true, confirmed = false;
  @override
  bool get dirty => saved != null && (saved!.content != controller.text || saved!.enabled != enabled);
  @override
  bool get saving => busy && saved != null && !_initializing;
  bool _initializing = true;

  @override
  void settled() => _initializing = false;

  @override
  void initState() {
    super.initState();
    saved = widget.session.queries.peek(Queries.instructions);
    protect(widget.session, SettingsDraft.instructions);
    if (saved != null) restore();

    watchResources(widget.session, {'instructions'}, () async {
      if (busy || dirty || ModalRoute.isCurrentOf(context) == false) throw const RetryResource();
      final previous = saved;
      final latest = await widget.session.queries.fresh(Queries.instructions);
      if (!mounted) return;
      // Typing or saving may have started while the read was in flight.
      if (busy || dirty || saved != previous || ModalRoute.isCurrentOf(context) == false) {
        throw const RetryResource();
      }
      if (previous?.content == latest.content && previous?.enabled == latest.enabled) return;
      setState(() {
        saved = latest;
        restore();
      });
    });
    request();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void restore() {
    controller.text = saved!.content;
    enabled = saved!.enabled;
    error = null;
    confirmed = false;
  }

  Future<void> request([CustomInstructions? value]) => run(() async {
    confirmed = false;
    final result = value == null
        ? await widget.session.queries.fetch(Queries.instructions)
        : await widget.session.queries.saveInstructions(value);
    if (!mounted || (value == null && dirty)) return;
    saved = result;
    restore();
    confirmed = value != null;
  });

  Future<void> reset() async {
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.instructionsReset,
      action: context.l10n.instructionsReset,
      description: context.l10n.instructionsResetHint,
    );
    if (ok == true && mounted) await request(const CustomInstructions());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final count = controller.text.runes.length;
    final invalid = count > CustomInstructions.limit;
    return SettingsPage(
      pattern: Editing(
        label: l.commonSave,
        busy: saving,
        save: busy || invalid || !dirty
            ? null
            : () => request(CustomInstructions(enabled: enabled, content: controller.text)),
      ),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.instructions),
      error: error,
      retry: saved == null ? request : null,
      children: [
        if (saved == null && busy)
          LoadingRegion(
            child: TRSettingsForm(
              children: [
                TRNavigationRow.staticContent(
                  label: Text(l.instructionsEnable),
                  description: Text(l.instructionsHint),
                  trailing: loadingSwitch,
                ),
                const LoadingField(lines: 8),
              ],
            ),
          )
        else if (saved != null) ...[
          TRSettingsForm(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.instructionsEnable),
                description: Text(l.instructionsHint),
                checked: enabled,
                onChanged: saving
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
                    enabled: !saving,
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
