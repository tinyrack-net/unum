import '../text_roles.dart';
import '../command_lane.dart';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:uuid/uuid.dart';

import '../chat/model_effort.dart';
import '../chat/model_picker.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'agent_permissions.dart';
import 'settings_page.dart' show SettingsCategory;

/// The list and the detail route share one revisioned collection. Never merge
/// a background read into a draft: even changes to a sibling affect its revision.
class InstructionsPage extends StatefulWidget {
  const InstructionsPage({required this.session, this.leading, this.id, this.copyId, super.key});
  final AppSession session;
  final Widget? leading;
  final String? id, copyId;
  @override
  State<InstructionsPage> createState() => _InstructionsPageState();
}

class _InstructionsPageState extends State<InstructionsPage>
    with CommandLane, SettingsAsyncAction, SettingsEditorController, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final queries = widget.session.queries;
  final name = TextEditingController(),
      description = TextEditingController(),
      instructions = TextEditingController();
  final inputFocus = FocusNode();
  AgentProfiles? saved;
  AgentProfile? original;
  bool get creating => widget.id == 'new';
  bool get editing => widget.id != null;
  late final String newId = const Uuid().v4();
  bool enabled = true, agentEdit = false, allowSubagent = false, makeDefault = false;
  ModelChoice? model;
  String? effort;
  bool useSystem = true;
  Map<String, String> rules = {};
  bool writing = false;
  @override
  bool get saving => writing;
  @override
  bool get dirty {
    final a = original;
    if (a == null) return false;
    return name.text != a.name ||
        description.text != a.description ||
        instructions.text != a.instructions ||
        enabled != a.enabled ||
        agentEdit != a.agentEdit ||
        allowSubagent != a.allowSubagent ||
        makeDefault != (a.id == saved!.defaultId) ||
        !mapEquals(rules, a.permissions) ||
        useSystem != (a.model == null) ||
        (!useSystem &&
            (model?.provider != a.model?.provider ||
                model?.model != a.model?.model ||
                effort != a.model?.effort));
  }

  @override
  void initState() {
    super.initState();
    if (editing) {
      protect(widget.session, SettingsDraft.instructions);
    } else {
      queries.agentRevision.addListener(_updated);
    }
    final cached = queries.peek(Queries.agents);
    if (!creating && cached != null) restore(cached);
    watchResources(widget.session, {'agents', 'instructions'}, () async {
      if (busy || dirty || ModalRoute.isCurrentOf(context) == false) throw const RetryResource();
      final previous = saved;
      final latest = await queries.fresh(Queries.agents);
      if (!mounted) return;
      if (busy || dirty || saved != previous || ModalRoute.isCurrentOf(context) == false) {
        throw const RetryResource();
      }
      setState(() => restore(latest));
    });
    load();
  }

  void _updated() {
    if (queries.currentAgents case final data?) setState(() => restore(data));
  }

  @override
  void dispose() {
    if (!editing) queries.agentRevision.removeListener(_updated);
    inputFocus.dispose();
    for (final c in [name, description, instructions]) {
      c.dispose();
    }
    super.dispose();
  }

  void restore(AgentProfiles data) {
    saved = data;
    error = null;
    if (!editing) return;
    final source = data.agents.where((a) => a.id == (creating ? widget.copyId : widget.id)).firstOrNull;
    original = creating && widget.copyId == null ? AgentProfile(id: newId, name: '') : source;
    final a = original;
    if (a == null) return;
    name.text = creating && source != null ? '${a.name} (2)' : a.name;
    description.text = a.description;
    if (instructions.text != a.instructions) instructions.text = a.instructions;
    enabled = a.enabled;
    agentEdit = a.agentEdit;
    allowSubagent = a.allowSubagent;
    makeDefault = !creating && a.id == data.defaultId;
    rules = {...a.permissions};
    final pin = a.model;
    useSystem = pin == null;
    model = pin == null ? null : (provider: pin.provider!, model: pin.model!);
    effort = pin?.effort;
  }

  Future<void> load() => runRead(() async {
    final previous = saved;
    final data = await queries.fetch(Queries.agents);
    if (mounted && saved == previous && !dirty) restore(data);
  });

  // ModelSelect displays the configured default for a null value and won't
  // notify when it's reselected. Pin that exact model when leaving inheritance.
  Future<void> chooseSystem(bool value) async {
    if (value || model != null) {
      setState(() => useSystem = value);
      return;
    }
    await run(() async {
      final catalog = await queries.fetch(Queries.providers);
      if (!mounted) return;
      final provider = catalog.providers.where((p) => p.id == catalog.defaultId).firstOrNull;
      if (provider != null) model = (provider: provider.id, model: provider.model);
      useSystem = false;
    });
  }

  Future<void> write({bool remove = false}) async {
    if (busy || writing) return;
    final data = saved!;
    final id = creating ? newId : original!.id;
    final next = AgentProfile(
      id: id,
      name: name.text.trim(),
      description: description.text.trim(),
      instructions: instructions.text,
      enabled: enabled,
      agentEdit: agentEdit,
      allowSubagent: allowSubagent,
      permissions: {...rules},
      model: remove || useSystem ? null : ModelSelection(model!.provider, model!.model, effort: effort),
    );
    final value = AgentProfiles(
      revision: data.revision,
      defaultId: !remove && makeDefault ? id : data.defaultId,
      agents: [
        for (final a in data.agents)
          if (a.id != id) a else if (!remove) next,
        if (creating) next,
      ],
    );
    writing = true;
    bool success = false;
    await run(() async {
      final AgentProfiles result;
      try {
        result = await queries.saveAgents(value);
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        if (mounted) error = context.l10n.draftConflict;
        return;
      }
      if (!mounted) return;
      if (!remove && !creating) restore(result);
      success = true;
    });
    if (!mounted) return;
    setState(() => writing = false);
    if (!success) return;
    if (remove || creating) {
      releaseDraft();
      if (ModalRoute.isCurrentOf(context) == true) {
        context.go(Routes.settingsCategory(SettingsCategory.agents));
      }
    } else {
      TRToast.show(context, message: context.l10n.instructionsSaved, variant: TRStatusVariant.success);
    }
  }

  @override
  Future<bool> confirmExit() async {
    final refocus = dirty && !saving && (inputFocus.hasFocus || instructions.text != original?.instructions);
    final leave = await super.confirmExit();
    if (!leave && refocus && mounted && !saving && ModalRoute.isCurrentOf(context) == true) {
      inputFocus.requestFocus();
    }
    return leave;
  }

  void open(String id, {String? copy}) {
    final path = Routes.detail(SettingsCategory.agents, id);
    context.go(copy == null ? path : Uri(path: path, queryParameters: {'copy': copy}).toString());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = saved;
    if (!editing) {
      final create = CollectionCreate(l.profileNew, data == null ? null : () => open('new'));
      return SettingsPage(
        pattern: Collection(create: create),
        heading: const SettingsHeading.category(SettingsCategory.agents),
        leading: widget.leading,
        error: error,
        retry: retryRead,
        children: [
          ...settingsCollection<AgentProfile>(
            items: data?.agents,
            error: error,
            skeleton: const LoadingRows(settings: true, description: true),
            empty: create.empty(),
            content: (agents) => [
              TRSettingsGroup(
                children: [
                  for (final a in agents)
                    TRNavigationRow(
                      label: Text(a.name),
                      description: Text(
                        [
                          if (a.description.isNotEmpty) a.description,
                          a.model?.model ?? l.scheduleDefaultModel,
                          if (a.permissions.isNotEmpty) l.policyExceptionCount(a.permissions.length),
                        ].join(' · '),
                      ),
                      trailing: a.id == data?.defaultId ? Text(l.commonDefault) : null,
                      onPressed: () => open(a.id),
                    ),
                ],
              ),
            ],
          ),
        ],
      );
    }
    final a = original;
    final count = instructions.text.runes.length;
    final needsDescription = allowSubagent && description.text.trim().isEmpty;
    final invalid =
        needsDescription ||
        count > AgentProfile.limit ||
        name.text.trim().isEmpty ||
        (!useSystem && model == null);
    final isDefault = !creating && a != null && data?.defaultId == a.id;
    return SettingsPage(
      pattern: Editing(label: l.commonSave, busy: saving, save: busy || invalid || !dirty ? null : write),
      leading: widget.leading,
      heading: SettingsHeading.secondary(creating ? l.profileNew : a?.name ?? l.profileAgents),
      error: error ?? (data != null && a == null ? l.profileMissing : null),
      retry: retryRead,
      children: [
        if (data == null && busy)
          LoadingRegion(
            child: TRSettingsForm(
              children: [
                LoadingField(label: l.commonName),
                LoadingField(label: l.profileRole),
                TRNavigationRow.staticContent(label: Text(l.profileDelegate), trailing: loadingSwitch),
              ],
            ),
          ),
        if (data == null && busy)
          LoadingRegion(
            child: TRSettingsForm(
              children: [
                TRNavigationRow.staticContent(
                  label: Text(l.instructionsEnable),
                  description: Text(l.instructionsHint),
                  trailing: loadingSwitch,
                ),
                LoadingField.input(
                  label: l.skillsInstructions,
                  lines: 6,
                  helperText: '0 / ${AgentProfile.limit}',
                ),
                TRNavigationRow.staticContent(
                  label: Text(l.instructionsAgentEdit),
                  description: Text(l.instructionsAgentEditHint),
                  trailing: loadingSwitch,
                ),
              ],
            ),
          ),
        if (data == null && busy) ...[
          for (final label in [l.profileSystem, l.profileDefault])
            LoadingRegion(
              child: TRSettingsGroup(
                children: [TRNavigationRow.staticContent(label: Text(label), trailing: loadingSwitch)],
              ),
            ),
          LoadingRegion(
            child: TRSettingsForm(
              children: [TRDisclosureRow.placeholder(label: Text(l.policyAdvancedPermissions))],
            ),
          ),
        ],
        if (a != null) ...[
          TRSettingsForm(
            children: [
              TRTextField(
                label: l.commonName,
                controller: name,
                placeholder: l.profileNameExample,
                textInputAction: TextInputAction.next,
                enabled: !saving,
                onChanged: (_) => setState(() {}),
              ),
              TRTextField(
                label: l.profileRole,
                controller: description,
                placeholder: l.profileRoleExample,
                errorText: needsDescription ? l.profileNeedsDescription : null,
                enabled: !saving,
                maxLines: null,
                onChanged: (_) => setState(() {}),
              ),
              TRNavigationRow.toggle(
                label: Text(l.profileDelegate),
                checked: allowSubagent,
                onChanged: saving ? null : (v) => setState(() => allowSubagent = v),
              ),
            ],
          ),
          TRSettingsForm(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.instructionsEnable),
                description: Text(l.instructionsHint),
                checked: enabled,
                onChanged: saving ? null : (v) => setState(() => enabled = v),
              ),
              TRTextField(
                label: l.skillsInstructions,
                controller: instructions,
                focusNode: inputFocus,
                enabled: !saving,
                placeholder: l.instructionsExample,
                minLines: 6,
                maxLines: null,
                helperText: '$count / ${AgentProfile.limit}',
                errorText: count > AgentProfile.limit
                    ? '${l.instructionsLimit} · $count / ${AgentProfile.limit}'
                    : null,
                onChanged: (_) => setState(() {}),
              ),
              TRNavigationRow.toggle(
                label: Text(l.instructionsAgentEdit),
                description: Text(l.instructionsAgentEditHint),
                checked: enabled && agentEdit,
                onChanged: saving || !enabled ? null : (v) => setState(() => agentEdit = v),
              ),
            ],
          ),
          TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.profileSystem),
                checked: useSystem,
                onChanged: busy ? null : chooseSystem,
              ),
            ],
          ),
          if (!useSystem)
            ModelOptionsBuilder(
              session: widget.session,
              choice: model,
              builder: (context, options) => ModelSelect(
                session: widget.session,
                value: model,
                label: l.modelName,
                enabled: !saving,
                onChanged: (v) => setState(() {
                  model = v;
                  // Levels differ between models.
                  effort = null;
                }),
                after: [
                  ?effortSelect(
                    context,
                    options: options,
                    value: effort,
                    inherited: options?.defaultEffort,
                    enabled: !saving,
                    onChanged: (v) => setState(() => effort = v),
                  ),
                ],
              ),
            ),
          TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.profileDefault),
                checked: makeDefault,
                onChanged: saving || isDefault ? null : (v) => setState(() => makeDefault = v),
              ),
            ],
          ),
          PermissionLinks(
            session: widget.session,
            policy: ToolPolicy(mode: 'auto', rules: rules),
            disabled: saving,
            onProfile: (v) => setState(() => rules = v.rules),
          ),
          if (!creating)
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(l.commonDuplicate),
                  onPressed: busy || dirty ? null : () => open('new', copy: a.id),
                ),
                TRNavigationRow(
                  label: AppText.destructive(l.commonDelete),
                  description: isDefault ? Text(l.profileDeleteHint) : null,
                  disclosure: false,
                  onPressed: busy || isDefault || dirty
                      ? null
                      : () async {
                          if (await confirmSettingsDanger(
                                context,
                                title: l.commonDeletePrompt(a.name),
                                action: l.commonDelete,
                                description: l.profileDelete,
                              ) &&
                              mounted) {
                            await write(remove: true);
                          }
                        },
                ),
              ],
            ),
        ],
      ],
    );
  }
}
