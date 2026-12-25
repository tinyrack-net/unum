import '../action_roles.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'chat_layout.dart';

/// Runs in submission order, independent of batch. Selection opens the inspector outside the list.
class SubagentList extends StatelessWidget {
  const SubagentList({
    super.key,
    this.live = false,
    this.inline = false,
    required this.runs,
    required this.onSelect,
    required this.onStopAll,
  });

  final bool live, inline;
  final List<SubagentRun> runs;
  final ValueChanged<SubagentRun> onSelect;
  final VoidCallback? onStopAll;

  @override
  Widget build(BuildContext context) {
    if (runs.isEmpty) return const SizedBox.shrink();
    final l = context.l10n;
    final active = runs.any((run) => run.active);
    final colors = context.tinyrackTheme;
    return TRFlowColumn.related(
      children: [
        if (!inline || (active && onStopAll != null))
          TRSectionHeader(
            title: inline
                ? l.agentsActive('${runs.where((r) => r.active).length}')
                : live
                ? l.agentsActive('${runs.length}')
                : l.agentsSummary('${runs.where((r) => !r.active).length}/${runs.length}'),
            trailing: Visibility(
              maintainState: true,
              maintainAnimation: true,
              maintainSize: true,
              visible: active && onStopAll != null,
              child: TRIconButton(
                uiSize: UnumSize.secondary(context),
                appearance: AppAction.auxiliary,
                icon: const Icon(LucideIcons.square),
                label: l.agentsStopAll,
                onPressed: active ? onStopAll : null,
              ),
            ),
          ),
        TRDividedRows(
          children: [
            for (final run in runs)
              TRNavigationRow(
                key: ValueKey(run.id),
                onPressed: () => onSelect(run),
                leading: ExcludeSemantics(
                  child: TRTooltip(
                    message: l.statusLabel(run.status),
                    child: switch (run.status) {
                      'running' => const TRSpinner(),
                      'waiting_for_approval' => Icon(LucideIcons.circlePause, color: colors.warning),
                      'completed' => Icon(LucideIcons.circleCheck, color: colors.success),
                      'failed' => Icon(LucideIcons.circleX, color: colors.danger),
                      'queued' => const Icon(LucideIcons.clock),
                      _ => const Icon(LucideIcons.circleStop),
                    },
                  ),
                ),
                label: Semantics(
                  label: '${run.title} ${l.statusLabel(run.status)}',
                  excludeSemantics: true,
                  child: TRText.inherit(run.title, truncate: true),
                ),
                description: live && !inline ? Text(l.statusLabel(run.status)) : null,
                trailing: SizedBox(width: ChatLayout.elapsedColumnWidth, child: _Elapsed(run)),
              ),
          ],
        ),
      ],
    );
  }
}

class _Elapsed extends StatelessWidget {
  const _Elapsed(this.run);
  final SubagentRun run;

  @override
  Widget build(BuildContext context) {
    if (!run.active || run.finishedAt != null) return _time(run.finishedAt);
    return StreamBuilder<int>(
      stream: Stream.periodic(const Duration(seconds: 1), (tick) => tick),
      builder: (_, _) => _time(DateTime.now().millisecondsSinceEpoch ~/ 1000),
    );
  }

  Widget _time(int? end) {
    final seconds = end == null ? null : end - run.startedAt;
    String two(int value) => value.toString().padLeft(2, '0');
    return AppText.caption(
      seconds == null || seconds < 0 ? '—' : '${two(seconds ~/ 60)}:${two(seconds % 60)}',
      align: TRTextAlign.end,
      truncate: true,
    );
  }
}
