import '../queries.dart';
import '../settings_framework.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';

class SubagentsPage extends StatefulWidget {
  const SubagentsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<SubagentsPage> createState() => _SubagentsPageState();
}

class _SubagentsPageState extends State<SubagentsPage> with SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  late final api = widget.session.api;
  SubagentSettings? settings;

  @override
  void initState() {
    super.initState();
    settings = widget.session.queries.peek(Queries.subagentSettings);

    load();
  }

  void load() => run(() async {
    settings = await widget.session.queries.fetch(Queries.subagentSettings);
  });

  Widget number(String label, int value, int max, ValueChanged<int> change) => TRSelect<int>.controlled(
    label: label,
    presentation: TRSelectPresentation.adaptive(context),
    enabled: !busy,
    value: value,
    items: [for (int n = 1; n <= max; n++) TRSelectItem(value: n, label: '$n')],
    onValueChange: (n) {
      if (n != null && n != value) change(n);
    },
  );
  Widget group(List<Widget> children) => TRSettingsForm(children: children);
  @override
  Widget build(BuildContext context) {
    final s = settings;
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      title: Text(context.l10n.settingsSubagents),
      error: error,
      retry: s == null ? load : null,
      children: [
        if (s != null || busy) ...[
          TRSettingsGroup(
            children: [
              if (s == null)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.agentsEnable),
                  description: Text(context.l10n.agentsDelegationHint),
                  trailing: const LoadingRegion(child: loadingSwitch),
                )
              else
                TRNavigationRow.toggle(
                  label: Text(context.l10n.agentsEnable),
                  description: Text(context.l10n.agentsDelegationHint),
                  checked: s.enabled,
                  onChanged: busy
                      ? null
                      : (v) => run(() async => settings = await api.updateSubagents(enabled: v)),
                ),
            ],
          ),
          if (s == null)
            LoadingRegion(
              child: group([
                for (final label in [
                  context.l10n.agentsConcurrent,
                  context.l10n.agentsSteps,
                  context.l10n.agentsMaxTasks,
                ])
                  TRNavigationRow.staticContent(label: Text(label), description: const LoadingLine(.2)),
              ]),
            )
          else if (s.enabled)
            group([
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
        ],
      ],
    );
  }
}
