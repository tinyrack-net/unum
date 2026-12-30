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
import '../widgets.dart' show Section;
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

  /// Null when the server has no global instructions.
  bool? inherit;
  Map<String, String> rules = {};
  bool writing = false;
  @override
  bool get saving => writing;
  @override
  bool get dirty {
    final a = original;
    if (a == null) return false;
    return name.text.trim() != a.name.trim() ||
        description.text.trim() != a.description.trim() ||
        instructions.text != a.instructions ||
        enabled != a.enabled ||
        agentEdit != a.agentEdit ||
        inherit != a.inheritInstructions ||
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
    original = creating && widget.copyId == null
        ? AgentProfile(
            id: newId,
            name: '',
            inheritInstructions: data.globalInstructions == null ? null : true,
          )
        : source;
    final a = original;
    if (a == null) return;
    name.text = creating && source != null ? '${a.name} (2)' : a.name;
    description.text = a.description;
    if (instructions.text != a.instructions) instructions.text = a.instructions;
    enabled = a.enabled;
    agentEdit = a.agentEdit;
    inherit = a.inheritInstructions;
    allowSubagent = a.allowSubagent;
    makeDefault = !creating && a.id == data.defaultId;
    rules = {...a.permissions};
    final pin = a.model;
    useSystem = pin == null;
    model = pin == null ? null : (provider: pin.provider!, model: pin.model!);
    effort = pin?.effort;
  }

  /// Moves the draft onto a newer document: untouched fields follow the server.
  /// Returns false and changes nothing when a field changed on both sides.
  bool rebase(AgentProfiles data) {
    final before = original!;
    final wasDefault = !creating && before.id == saved!.defaultId;
    if (makeDefault != wasDefault && data.defaultId != saved!.defaultId && data.defaultId != before.id) {
      return false;
    }
    if (creating) {
      saved = data;
      return true;
    }
    final next = data.agents.firstWhere((a) => a.id == before.id);
    (String?, String?, String?)? pin(ModelSelection? m) => m == null ? null : (m.provider, m.model, m.effort);
    var conflict = false;
    final takes = <VoidCallback>[];
    void merge<V>(V draft, V old, V latest, VoidCallback take, [bool Function(V, V)? equals]) {
      bool same(V a, V b) => equals?.call(a, b) ?? a == b;
      if (same(draft, latest) || same(old, latest)) return;
      if (same(draft, old)) {
        takes.add(take);
      } else {
        conflict = true;
      }
    }

    merge(name.text.trim(), before.name.trim(), next.name.trim(), () => name.text = next.name);
    merge(
      description.text.trim(),
      before.description.trim(),
      next.description.trim(),
      () => description.text = next.description,
    );
    merge(
      instructions.text,
      before.instructions,
      next.instructions,
      () => instructions.text = next.instructions,
    );
    merge(enabled, before.enabled, next.enabled, () => enabled = next.enabled);
    merge(agentEdit, before.agentEdit, next.agentEdit, () => agentEdit = next.agentEdit);
    merge(
      inherit,
      before.inheritInstructions,
      next.inheritInstructions,
      () => inherit = next.inheritInstructions,
    );
    merge(allowSubagent, before.allowSubagent, next.allowSubagent, () => allowSubagent = next.allowSubagent);
    final isDefault = next.id == data.defaultId;
    merge(makeDefault, wasDefault, isDefault, () => makeDefault = isDefault);
    // Rules depend on each other, so two edited sets are never combined.
    merge(
      rules,
      before.permissions,
      next.permissions,
      () => rules = {...next.permissions},
      mapEquals<String, String>,
    );
    merge(useSystem ? null : (model?.provider, model?.model, effort), pin(before.model), pin(next.model), () {
      final m = next.model;
      useSystem = m == null;
      model = m == null ? null : (provider: m.provider!, model: m.model!);
      effort = m?.effort;
    });
    if (conflict) return false;
    setState(() {
      for (final take in takes) {
        take();
      }
      original = next;
      saved = data;
    });
    return true;
  }

  Future<void> load() => runRead(() async {
    final previous = saved;
    final data = await queries.fetch(Queries.agents);
    // An open permission page edits the rules it was given; Save rebases them.
    if (mounted && saved == previous && !dirty && ModalRoute.isCurrentOf(context) != false) restore(data);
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
      model = catalog.defaultModel;
      useSystem = false;
    });
  }

  /// The draft on top of [data], the document it was last rebased onto.
  AgentProfiles compose(AgentProfiles data, String id) {
    final next = AgentProfile(
      id: id,
      name: name.text.trim(),
      description: description.text.trim(),
      instructions: instructions.text,
      enabled: enabled,
      agentEdit: agentEdit,
      inheritInstructions: inherit,
      allowSubagent: allowSubagent,
      permissions: {...rules},
      model: useSystem ? null : ModelSelection(model!.provider, model!.model, effort: effort),
    );
    return data.change(
      defaultId: makeDefault ? id : data.defaultId,
      agents: [
        for (final a in data.agents) a.id == id ? next : a,
        // A lost response may have hidden an earlier success of this creation.
        if (!data.agents.any((a) => a.id == id)) next,
      ],
    );
  }

  Future<void> write({bool remove = false}) async {
    if (busy || writing) return;
    final l = context.l10n;
    final id = creating ? newId : original!.id;
    writing = true;
    bool success = false;
    await run(() async {
      AgentProfiles? result;
      // All agents share one revision. Another agent's change only needs a new
      // base; a change to the same field is the user's to resolve.
      for (var attempt = 0; result == null; attempt++) {
        final latest = await queries.fresh(Queries.agents);
        if (!mounted) return;
        if (!creating && !latest.agents.any((a) => a.id == id)) {
          error = l.profileMissing;
          return;
        }
        if (!remove && !rebase(latest)) {
          error = l.draftConflict;
          return;
        }
        try {
          result = await queries.saveAgents(
            remove
                ? latest.change(
                    agents: [
                      for (final a in latest.agents)
                        if (a.id != id) a,
                    ],
                  )
                : compose(latest, id),
          );
        } on ApiException catch (e) {
          if (e.status != 409) rethrow;
          if (attempt == 0) continue;
          if (mounted) error = l.draftConflict;
          return;
        }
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
          if (data == null && error == null)
            const LoadingRegion(child: LoadingRows(settings: true, description: true, widths: [.58]))
          else if (data?.globalInstructions != null)
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(l.instructionsGlobal),
                  description: Text(l.instructionsGlobalHint),
                  onPressed: () => context.go(Routes.settingsEntry(SettingsCategory.instructions)),
                ),
              ],
            ),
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
    const instructionLines = 4;
    final loading = data == null && busy;
    Widget form(List<Widget> rows) {
      final group = TRSettingsForm(children: rows);
      return loading ? LoadingRegion(child: group) : group;
    }

    TRNavigationRow toggle(String label, bool checked, ValueChanged<bool>? change) {
      if (loading) {
        return TRNavigationRow.staticContent(label: Text(label), trailing: loadingSwitch);
      }
      return TRNavigationRow.toggle(label: Text(label), checked: checked, onChanged: saving ? null : change);
    }

    final systemModel = toggle(l.profileSystem, useSystem, busy ? null : chooseSystem);
    final defaultAgent = toggle(
      l.profileDefault,
      makeDefault,
      isDefault ? null : (v) => setState(() => makeDefault = v),
    );
    return SettingsPage(
      pattern: Editing(
        dirty: dirty,
        valid: !invalid,
        label: l.commonSave,
        busy: saving,
        save: busy || invalid || !dirty ? null : write,
      ),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        creating ? l.profileNew : a?.name ?? l.profileAgents,
        readingColumn: true,
      ),
      error: error ?? (data != null && a == null ? l.profileMissing : null),
      retry: retryRead,
      children: [
        if (loading || a != null) ...[
          form([
            if (loading)
              LoadingField(inlineValue: true, label: l.commonName)
            else
              TRTextField(
                inlineValue: true,
                label: l.commonName,
                controller: name,
                placeholder: l.profileNameExample,
                textInputAction: TextInputAction.next,
                enabled: !saving,
                onChanged: (_) => setState(() {}),
              ),
            // The example wraps by language and width. Keep the actual field
            // while loading instead of guessing its line count.
            TRTextField(
              label: l.profileRole,
              controller: description,
              placeholder: l.profileRoleExample,
              errorText: !loading && needsDescription ? l.profileNeedsDescription : null,
              enabled: !saving && !loading,
              maxLines: null,
              onChanged: (_) => setState(() {}),
            ),
          ]),
          form([
            defaultAgent,
            toggle(l.profileDelegate, allowSubagent, (v) => setState(() => allowSubagent = v)),
          ]),
          Section(
            title: l.customInstructions,
            child: form([
              if (loading)
                TRSelect<bool>.loading(
                  label: l.instructionsSource,
                  inlineValue: true,
                  loadingLabel: l.demoLoading,
                )
              else if (inherit != null)
                TRSelect<bool>.controlled(
                  label: l.instructionsSource,
                  inlineValue: true,
                  presentation: TRSelectPresentation.adaptive(context),
                  value: inherit,
                  enabled: !saving,
                  items: [
                    TRSelectItem(
                      value: true,
                      label: l.instructionsUseGlobal,
                      description: l.instructionsUseGlobalHint,
                    ),
                    TRSelectItem(
                      value: false,
                      label: l.instructionsUseOwn,
                      description: l.instructionsUseOwnHint,
                    ),
                  ],
                  onValueChange: (v) {
                    if (v != null) setState(() => inherit = v);
                  },
                ),
              if (inherit != true) ...[
                toggle(l.instructionsEnable, enabled, (v) => setState(() => enabled = v)),
                if (loading)
                  LoadingField.input(
                    label: l.skillsInstructions,
                    lines: instructionLines,
                    helperText: '0 / ${AgentProfile.limit}',
                  )
                else
                  TRTextField(
                    label: l.skillsInstructions,
                    controller: instructions,
                    focusNode: inputFocus,
                    enabled: !saving,
                    placeholder: l.instructionsExample,
                    minLines: instructionLines,
                    maxLines: null,
                    helperText: '$count / ${AgentProfile.limit}',
                    errorText: count > AgentProfile.limit
                        ? '${l.instructionsLimit} · $count / ${AgentProfile.limit}'
                        : null,
                    onChanged: (_) => setState(() {}),
                  ),
                toggle(
                  inherit == null && !loading ? l.instructionsAgentEdit : l.instructionsAgentEditOwn,
                  enabled && agentEdit,
                  enabled ? (v) => setState(() => agentEdit = v) : null,
                ),
              ],
            ]),
          ),
          Section(
            title: l.settingsModel,
            child: useSystem
                ? form([systemModel])
                : ModelOptionsBuilder(
                    session: widget.session,
                    choice: model,
                    builder: (context, options) => ModelSelect(
                      session: widget.session,
                      value: model,
                      label: l.modelName,
                      before: [systemModel],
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
          ),
          Section(
            title: l.settingsPolicy,
            child: PermissionLinks(
              profile: true,
              agentName: name.text,
              session: widget.session,
              policy: loading ? null : ToolPolicy(mode: 'auto', rules: rules),
              disabled: loading || saving,
              ownerDirty: () => dirty,
              onDraft: (next) => setState(() => rules = next),
            ),
          ),
          if (!creating && a != null)
            TRSettingsGroup(
              children: [
                if (widget.session.developerActive)
                  TRNavigationRow(
                    label: Text(l.agentPreviewTitle),
                    description: Text(l.agentPreviewSubtitle),
                    onPressed: busy || dirty
                        ? null
                        : () {
                            final path = Routes.agentPreview(a.id);
                            if (GoRouterState.of(context).uri.path.startsWith('${Routes.search}/')) {
                              context.push('${Routes.search}$path');
                            } else {
                              context.go(path);
                            }
                          },
                  ),
                TRNavigationRow(
                  label: Text(l.commonDuplicate),
                  disclosure: false,
                  onPressed: busy || dirty ? null : () => open('new', copy: a.id),
                ),
                settingsDangerRow(
                  label: l.commonDelete,
                  busy: busy,
                  dirty: dirty,
                  description: isDefault ? l.profileDeleteHint : null,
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
