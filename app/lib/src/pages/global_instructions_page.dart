import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

/// Edits the text shared by every agent that inherits. It lives in the same
/// revisioned document as the agents, so any concurrent edit is a conflict.
class GlobalInstructionsPage extends StatefulWidget {
  const GlobalInstructionsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<GlobalInstructionsPage> createState() => _GlobalInstructionsPageState();
}

class _GlobalInstructionsPageState extends State<GlobalInstructionsPage>
    with CommandLane, SettingsAsyncAction, SettingsEditorController, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final queries = widget.session.queries;
  final content = TextEditingController();
  AgentProfiles? saved;
  bool agentEdit = false, writing = false;

  @override
  bool get saving => writing;
  @override
  bool get dirty {
    final g = saved?.globalInstructions;
    return g != null && (content.text != g.content || agentEdit != g.agentEdit);
  }

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.instructions);
    if (queries.peek(Queries.agents) case final cached?) restore(cached);
    watchResources(widget.session, {'agents', 'instructions'}, () async {
      if (busy || dirty) throw const RetryResource();
      final previous = saved;
      final latest = await queries.fresh(Queries.agents);
      if (!mounted) return;
      if (busy || dirty || saved != previous) throw const RetryResource();
      setState(() => restore(latest));
    });
    load();
  }

  @override
  void dispose() {
    content.dispose();
    super.dispose();
  }

  void restore(AgentProfiles data) {
    saved = data;
    error = null;
    final g = data.globalInstructions;
    if (g == null) return;
    if (content.text != g.content) content.text = g.content;
    agentEdit = g.agentEdit;
  }

  Future<void> load() => runRead(() async {
    final previous = saved;
    final data = await queries.fetch(Queries.agents);
    if (mounted && saved == previous && !dirty) restore(data);
  });

  Future<void> write() async {
    if (busy || writing) return;
    final value = saved!.change(
      globalInstructions: GlobalInstructions(content: content.text, agentEdit: agentEdit),
    );
    writing = true;
    var success = false;
    await run(() async {
      try {
        final result = await queries.saveAgents(value);
        if (!mounted) return;
        restore(result);
        success = true;
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        if (mounted) error = context.l10n.draftConflict;
      }
    });
    if (!mounted) return;
    setState(() => writing = false);
    if (success) {
      TRToast.show(context, message: context.l10n.instructionsSaved, variant: TRStatusVariant.success);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = saved;
    final loading = data == null && busy;
    final count = content.text.runes.length;
    final over = count > AgentProfile.limit;
    TRNavigationRow toggle(String label, bool checked, ValueChanged<bool>? change) => loading
        ? TRNavigationRow.staticContent(label: Text(label), trailing: loadingSwitch)
        : TRNavigationRow.toggle(label: Text(label), checked: checked, onChanged: saving ? null : change);
    final form = TRSettingsForm(
      children: [
        if (loading)
          LoadingField.input(label: l.skillsInstructions, lines: 8, helperText: '0 / ${AgentProfile.limit}')
        else
          TRTextField(
            label: l.skillsInstructions,
            controller: content,
            enabled: !saving,
            placeholder: l.instructionsExample,
            minLines: 8,
            maxLines: null,
            helperText: '$count / ${AgentProfile.limit}',
            errorText: over ? '${l.instructionsLimit} · $count / ${AgentProfile.limit}' : null,
            onChanged: (_) => setState(() {}),
          ),
        toggle(l.instructionsAgentEditGlobal, agentEdit, (v) => setState(() => agentEdit = v)),
      ],
    );
    return SettingsPage(
      pattern: Editing(
        dirty: dirty,
        valid: !over,
        label: l.commonSave,
        busy: saving,
        save: busy || over || !dirty ? null : write,
      ),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.instructions),
      error: error ?? (data != null && data.globalInstructions == null ? l.instructionsGlobalMissing : null),
      retry: retryRead,
      children: [if (loading) LoadingRegion(child: form) else if (data?.globalInstructions != null) form],
    );
  }
}
