import 'package:agent_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';
import '../widgets.dart';

class SubagentsPage extends StatefulWidget {
  const SubagentsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<SubagentsPage> createState() => _SubagentsPageState();
}

class _SubagentsPageState extends State<SubagentsPage> {
  late final api = widget.session.api;
  SubagentSettings? settings;
  List<LlmProviderView> providers = [];
  List<SkillSummary> skills = [];
  List<McpServerInfo> services = [];
  Set<String> allowedSkills = {}, allowedServices = {};
  bool busy = false, enabled = true, readOnly = true;
  String? error, provider;
  int? editIndex, limit;
  final name = TextEditingController(),
      description = TextEditingController(),
      instructions = TextEditingController(),
      model = TextEditingController();
  @override
  void initState() {
    super.initState();
    load();
  }

  void load() => run(() async {
    settings = await api.subagentSettings();
    skills = await api.skills();
    services = await api.mcpServers();
    providers = (await api.providers()).providers.where((p) => !p.legacy).toList();
  });
  @override
  void dispose() {
    for (final c in [name, description, instructions, model]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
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

  void edit(int i) {
    final a = i < 0 ? null : settings!.agents[i];
    setState(() {
      editIndex = i;
      error = null;
      name.text = a?.name ?? '';
      description.text = a?.description ?? '';
      instructions.text = a?.instructions ?? '';
      enabled = a?.enabled ?? true;
      readOnly = a?.readOnly ?? true;
      provider = a?.provider;
      model.text = a?.model ?? '';
      limit = a?.maxSteps;
      allowedSkills = {...?a?.skills};
      allowedServices = {...?a?.mcpServers};
    });
  }

  void save({bool delete = false}) => run(() async {
    final agents = [...settings!.agents];
    final i = editIndex!;
    if (delete) {
      agents.removeAt(i);
    } else {
      final a = AgentDefinition(
        name: name.text.trim(),
        description: description.text.trim(),
        instructions: instructions.text.trim(),
        enabled: enabled,
        readOnly: readOnly,
        provider: provider,
        model: provider == null ? null : model.text.trim(),
        maxSteps: limit,
        skills: allowedSkills.toList(),
        mcpServers: allowedServices.toList(),
      );
      if (i < 0) {
        agents.add(a);
      } else {
        agents[i] = a;
      }
    }
    settings = await api.updateSubagents(agents: agents);
    editIndex = null;
  });
  Widget permission(String label, String id, Set<String> ids) => toggle(
    label,
    ids.contains(id),
    (v) => setState(() {
      if (v) {
        ids.add(id);
      } else {
        ids.remove(id);
      }
    }),
  );
  Widget toggle(String label, bool value, ValueChanged<bool> change) => Row(
    children: [
      Expanded(child: TRText(label)),
      Semantics(
        container: true,
        child: TRSwitch(semanticLabel: label, checked: value, onCheckedChange: busy ? null : change),
      ),
    ],
  );
  Widget number(String label, int value, int max, ValueChanged<int> change, {bool inherit = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.small,
    children: [
      TRText(label),
      TRSelect<int>.controlled(
        enabled: !busy,
        value: value,
        items: [
          if (inherit) TRSelectItem(value: 0, label: context.l10n.agentsUseGlobal),
          for (int n = 1; n <= max; n++) TRSelectItem(value: n, label: '$n'),
        ],
        onValueChange: (n) {
          if (n != null) change(n);
        },
      ),
    ],
  );
  Widget group(List<Widget> children) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: TRSpacing.large, children: children);
  @override
  Widget build(BuildContext context) {
    final s = settings;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(
          editIndex == null
              ? context.l10n.settingsSubagents
              : editIndex! < 0
              ? context.l10n.agentsNew
              : context.l10n.agentsEdit,
        ),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (s == null && busy) ...[
          Section(
            title: context.l10n.agentsDelegation,
            description: context.l10n.agentsDelegationHint,
            child: LoadingRegion(
              child: group([
                Row(
                  children: [
                    Expanded(child: TRText(context.l10n.agentsEnable)),
                    loadingSwitch,
                  ],
                ),
                for (final label in [
                  context.l10n.agentsConcurrent,
                  context.l10n.agentsSteps,
                  context.l10n.agentsMaxTasks,
                ])
                  LoadingField(label: label),
              ]),
            ),
          ),
          Section(
            title: context.l10n.agentsTitle,
            description: context.l10n.agentsSelect,
            child: LoadingRegion(
              child: group([
                for (final width in const [.37, .48])
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: TRSpacing.small,
                    children: [
                      FractionallySizedBox(widthFactor: width, child: const LoadingField()),
                      const LoadingLine(.8),
                      const LoadingLine(.63),
                    ],
                  ),
              ]),
            ),
          ),
        ],
        if (s == null && !busy) TRButton(onPressed: load, child: Text(context.l10n.routerRetry)),
        if (s != null && editIndex == null) ...[
          Section(
            title: context.l10n.agentsDelegation,
            description: context.l10n.agentsDelegationHint,
            child: group([
              toggle(
                context.l10n.agentsEnable,
                s.enabled,
                (v) => run(() async => settings = await api.updateSubagents(enabled: v)),
              ),
              number(
                context.l10n.agentsConcurrent,
                s.maxConcurrent,
                8,
                (n) => run(() async => settings = await api.updateSubagents(maxConcurrent: n)),
              ),
              number(
                context.l10n.agentsSteps,
                s.maxSteps,
                40,
                (n) => run(() async => settings = await api.updateSubagents(maxSteps: n)),
              ),
              number(
                context.l10n.agentsMaxTasks,
                s.maxRunsPerTurn,
                16,
                (n) => run(() async => settings = await api.updateSubagents(maxRunsPerTurn: n)),
              ),
            ]),
          ),
          Section(
            title: context.l10n.agentsTitle,
            description: context.l10n.agentsSelect,
            child: group([
              for (final (i, a) in s.agents.indexed)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: TRSpacing.small,
                  children: [
                    TRButton(onPressed: busy ? null : () => edit(i), child: Text(a.name)),
                    TRText(a.description),
                    TRText(
                      '${a.enabled
                          ? a.readOnly
                                ? context.l10n.commonReadOnly
                                : context.l10n.agentsStandard
                          : context.l10n.agentsDisabled} · ${a.model ?? context.l10n.agentsInherit}',
                    ),
                  ],
                ),
              TRButton(
                intent: TRIntent.primary,
                onPressed: busy || s.agents.length >= 32 ? null : () => edit(-1),
                child: Text(context.l10n.agentsAdd),
              ),
            ]),
          ),
        ],
        if (editIndex != null)
          Section(
            title: context.l10n.agentsSettings,
            description: context.l10n.agentsSettingsHint,
            child: group([
              toggle(context.l10n.agentsEnabled, enabled, (v) => setState(() => enabled = v)),
              TRTextField(label: context.l10n.agentsId, controller: name),
              TRTextField(label: context.l10n.agentsDescription, controller: description),
              TRText(context.l10n.skillsInstructions),
              TRTextarea(controller: instructions, minLines: 5, placeholder: context.l10n.agentsRole),
              toggle(context.l10n.commonReadOnly, readOnly, (v) => setState(() => readOnly = v)),
              if (!readOnly) TRText(context.l10n.agentsStandardHint),
              TRText(context.l10n.settingsSkills),
              if (skills.isEmpty) TRText(context.l10n.agentsNoSkills),
              for (final s in skills)
                permission(
                  s.enabled ? s.name : context.l10n.agentsUnavailable((s.name).toString()),
                  s.id,
                  allowedSkills,
                ),
              TRText(context.l10n.settingsMcp),
              if (services.isEmpty)
                TRText(context.l10n.agentsNoServices)
              else
                TRText(context.l10n.agentsServicesHint),
              for (final s in services)
                permission(
                  s.enabled ? s.title : context.l10n.agentsUnavailable((s.title).toString()),
                  s.id,
                  allowedServices,
                ),
              TRText(context.l10n.agentsProvider),
              TRSelect<String>.controlled(
                value: provider ?? '',
                items: [
                  TRSelectItem(value: '', label: context.l10n.agentsInherit),
                  if (provider != null && !providers.any((p) => p.id == provider))
                    TRSelectItem(value: provider!, label: context.l10n.agentsRemovedProvider),
                  for (final p in providers)
                    TRSelectItem(value: p.id, label: p.legacy ? context.l10n.providerInitial : p.name),
                ],
                onValueChange: (v) {
                  if (v != null) {
                    setState(() {
                      provider = v.isEmpty ? null : v;
                      model.text = providers.where((p) => p.id == v).firstOrNull?.model ?? '';
                    });
                  }
                },
              ),
              if (provider != null) ...[
                TRText(context.l10n.agentsProviderHint),
                TRTextField(label: context.l10n.modelIdentifier, controller: model),
              ],
              number(
                context.l10n.agentsStepLimit,
                limit ?? 0,
                40,
                (n) => setState(() => limit = n == 0 ? null : n),
                inherit: true,
              ),
              Wrap(
                spacing: TRSpacing.small,
                runSpacing: TRSpacing.small,
                children: [
                  TRButton(
                    intent: TRIntent.primary,
                    onPressed: busy ? null : () => save(),
                    child: Text(context.l10n.commonSave),
                  ),
                  TRButton(
                    onPressed: busy
                        ? null
                        : () => setState(() {
                            editIndex = null;
                            error = null;
                          }),
                    child: Text(context.l10n.commonCancel),
                  ),
                  if (editIndex! >= 0)
                    TRButton(
                      intent: TRIntent.danger,
                      appearance: TRAppearance.ghost,
                      onPressed: busy
                          ? null
                          : () async {
                              final ok = await showTRAlertDialog<bool>(
                                context: context,
                                builder: (context) => TRAlertDialog(
                                  title: Text(context.l10n.agentsDelete),
                                  description: Text(context.l10n.agentsDeleteHint),
                                  actions: [
                                    TRButton(
                                      onPressed: () => Navigator.pop(context, false),
                                      child: Text(context.l10n.commonCancel),
                                    ),
                                    TRButton(
                                      intent: TRIntent.danger,
                                      onPressed: () => Navigator.pop(context, true),
                                      child: Text(context.l10n.commonDelete),
                                    ),
                                  ],
                                ),
                              );
                              if (ok == true && mounted) save(delete: true);
                            },
                      child: Text(context.l10n.commonDelete),
                    ),
                ],
              ),
            ]),
          ),
      ],
    );
  }
}
