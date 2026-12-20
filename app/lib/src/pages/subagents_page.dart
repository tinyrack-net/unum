import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';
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
  bool busy = false;
  String? error;
  @override
  void initState() {
    super.initState();
    settings = widget.session.queries.peek(Queries.subagentSettings);

    load();
  }

  void load() => run(() async {
    settings = await widget.session.queries.fetch(Queries.subagentSettings);
  });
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

  Widget number(String label, int value, int max, ValueChanged<int> change) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.small,
    children: [
      TRText(label),
      TRSelect<int>.controlled(
        presentation: TRSelectPresentation.adaptive(context),
        enabled: !busy,
        value: value,
        items: [for (int n = 1; n <= max; n++) TRSelectItem(value: n, label: '$n')],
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
        title: Text(context.l10n.settingsSubagents),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (s == null && !busy)
          TRButton(onPressed: load, child: Text(context.l10n.routerRetry))
        else ...[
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
                  LoadingField(label: label),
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
