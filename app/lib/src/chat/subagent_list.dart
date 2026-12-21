import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

/// A batch in submission order. Selection opens the inspector outside the list.
class SubagentList extends StatelessWidget {
  const SubagentList({super.key, required this.runs, required this.onSelect, required this.onStopAll});

  final List<SubagentRun> runs;
  final ValueChanged<SubagentRun> onSelect;
  final VoidCallback? onStopAll;

  @override
  Widget build(BuildContext context) {
    if (runs.isEmpty) return const SizedBox.shrink();
    final l = context.l10n;
    final active = runs.any((run) => run.active);
    final working = runs.any((run) => run.active && run.status != 'waiting_for_approval');
    return TRListCard(
      header: TRSectionHeader(
        title: l.agentsSummary('${runs.where((r) => !r.active).length}/${runs.length}'),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: TRSpacing.small,
          children: [
            Visibility.maintain(
              visible: working,
              child: TickerMode(enabled: working, child: const TRSpinner()),
            ),
            Visibility(
              maintainState: true,
              maintainAnimation: true,
              maintainSize: true,
              visible: active && onStopAll != null,
              child: TRIconButton(
                appearance: TRAppearance.ghost,
                icon: const Icon(LucideIcons.square),
                label: l.agentsStopAll,
                onPressed: active ? onStopAll : null,
              ),
            ),
          ],
        ),
      ),
      children: [
        for (final run in runs)
          TRNavigationRow(
            key: ValueKey(run.id),
            disclosure: false,
            compact: true,
            onPressed: () => onSelect(run),
            label: Row(
              spacing: TRSpacing.small,
              children: [
                Expanded(child: TRText.inherit(run.title, truncate: true)),
                SizedBox(
                  width: TRSpacing.fourExtraLarge + TRSpacing.twoExtraLarge,
                  child: TRText(
                    l.statusLabel(run.status),
                    variant: TRTextVariant.caption,
                    color: switch (run.status) {
                      'waiting_for_approval' => TRTextColor.warning,
                      'completed' => TRTextColor.success,
                      'failed' => TRTextColor.danger,
                      _ => TRTextColor.muted,
                    },
                    truncate: true,
                  ),
                ),
                SizedBox(width: TRSpacing.fourExtraLarge, child: _Elapsed(run)),
              ],
            ),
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
    return TRText(
      seconds == null || seconds < 0 ? '—' : '${two(seconds ~/ 60)}:${two(seconds % 60)}',
      variant: TRTextVariant.caption,
      color: TRTextColor.muted,
      align: TRTextAlign.end,
      truncate: true,
    );
  }
}
