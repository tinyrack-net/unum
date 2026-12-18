import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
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
          if (inherit) const TRSelectItem(value: 0, label: 'Use global limit'),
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
              ? 'Subagents'
              : editIndex! < 0
              ? 'New agent'
              : 'Edit agent',
        ),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (busy) const Center(child: TRSpinner()),
        if (s == null && !busy) TRButton(onPressed: load, child: const Text('Retry')),
        if (s != null && editIndex == null) ...[
          Section(
            title: 'Delegation',
            description: 'Each agent gets its own context. Delegated tasks use extra model calls. Turning this off stops active agents.',
            child: group([
              toggle(
                'Enable subagents',
                s.enabled,
                (v) => run(() async => settings = await api.updateSubagents(enabled: v)),
              ),
              number(
                'Maximum concurrent agents',
                s.maxConcurrent,
                8,
                (n) => run(() async => settings = await api.updateSubagents(maxConcurrent: n)),
              ),
              number(
                'Maximum steps per agent',
                s.maxSteps,
                40,
                (n) => run(() async => settings = await api.updateSubagents(maxSteps: n)),
              ),
              number(
                'Maximum tasks per turn',
                s.maxRunsPerTurn,
                16,
                (n) => run(() async => settings = await api.updateSubagents(maxRunsPerTurn: n)),
              ),
            ]),
          ),
          Section(
            title: 'Agents',
            description: 'Select an agent to edit its instructions, permissions and model.',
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
                                ? "Read only"
                                : "Standard"
                          : "Disabled"} · ${a.model ?? "Follow parent"}',
                    ),
                  ],
                ),
              TRButton(
                intent: TRIntent.primary,
                onPressed: busy || s.agents.length >= 32 ? null : () => edit(-1),
                child: const Text('Add agent'),
              ),
            ]),
          ),
        ],
        if (editIndex != null)
          Section(
            title: 'Agent settings',
            description: 'Use a unique lowercase ID. The parent sees the description, not the instructions. Saving changes stops this agent’s current work.',
            child: group([
              toggle('Enabled', enabled, (v) => setState(() => enabled = v)),
              TRTextField(label: 'Agent ID', controller: name),
              TRTextField(label: 'Description', controller: description),
              const TRText('Instructions'),
              TRTextarea(
                controller: instructions,
                minLines: 5,
                placeholder: 'Describe the role and expected report…',
              ),
              toggle('Read only', readOnly, (v) => setState(() => readOnly = v)),
              if (!readOnly)
                const TRText(
                  'Standard agents can request command execution and file or note edits under your permission policy.',
                ),
              const TRText('Skills'),
              if (skills.isEmpty) const TRText('No saved skills. Project instructions are always included.'),
              for (final s in skills)
                permission(s.enabled ? s.name : '${s.name} (disabled)', s.id, allowedSkills),
              const TRText('MCP services'),
              if (services.isEmpty)
                const TRText('No services connected.')
              else
                const TRText(
                  'Only selected services are available. Read-only agents can use tools marked read-only by the service. Calls may send data outside AGENT.',
                ),
              for (final s in services)
                permission(s.enabled ? s.title : '${s.title} (disabled)', s.id, allowedServices),
              const TRText('Model provider'),
              TRSelect<String>.controlled(
                value: provider ?? '',
                items: [
                  const TRSelectItem(value: '', label: 'Follow parent'),
                  if (provider != null && !providers.any((p) => p.id == provider))
                    TRSelectItem(value: provider!, label: 'Removed provider'),
                  for (final p in providers) TRSelectItem(value: p.id, label: p.name),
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
                const TRText('This provider will receive the task, project instructions and tool results.'),
                TRTextField(label: 'Model ID', controller: model),
              ],
              number(
                'Step limit (capped by global limit)',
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
                    child: const Text('Save'),
                  ),
                  TRButton(
                    onPressed: busy
                        ? null
                        : () => setState(() {
                            editIndex = null;
                            error = null;
                          }),
                    child: const Text('Cancel'),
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
                                  title: const Text('Delete agent?'),
                                  description: const Text('Existing reports will remain in your chats.'),
                                  actions: [
                                    TRButton(
                                      onPressed: () => Navigator.pop(context, false),
                                      child: const Text('Cancel'),
                                    ),
                                    TRButton(
                                      intent: TRIntent.danger,
                                      onPressed: () => Navigator.pop(context, true),
                                      child: const Text('Delete'),
                                    ),
                                  ],
                                ),
                              );
                              if (ok == true && mounted) save(delete: true);
                            },
                      child: const Text('Delete'),
                    ),
                ],
              ),
            ]),
          ),
      ],
    );
  }
}
