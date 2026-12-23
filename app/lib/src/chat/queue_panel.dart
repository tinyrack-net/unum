import '../action_roles.dart';

import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';

enum _Panel { queue, agents, goal }

extension on GoalStatus {
  String label(BuildContext context) => switch (this) {
    GoalStatus.active => context.l10n.goalActive,
    GoalStatus.paused => context.l10n.statusPaused,
    GoalStatus.blocked => context.l10n.goalBlocked,
    GoalStatus.completed => context.l10n.goalCompleted,
  };
}

/// The triggers stay next to the editor as the list floats over the transcript.
class QueuePanel extends StatefulWidget {
  const QueuePanel({
    required this.queue,
    required this.running,
    required this.onChange,
    this.revealExtent,
    this.agents,
    this.goal,
    this.goalRequest = 0,
    this.onGoal,
    this.canResumeGoal = false,
    this.activeCount = 0,
    this.awaitingApproval = false,
    super.key,
  });

  static const gap = TRLayoutGap.inline;

  final QueueChanged queue;
  final bool running;
  final ValueChanged<QueueChange>? onChange;
  final QueueRevealExtent? revealExtent;
  final Widget? agents;
  final Goal? goal;
  final int goalRequest;
  final ValueChanged<GoalAction>? onGoal;
  final bool canResumeGoal;
  final int activeCount;
  final bool awaitingApproval;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.goalRequest > 0) _showGoal();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // The scaffold consumes keyboard insets, so the inherited MediaQuery may
  // not change while the available dock height changes.
  @override
  void didChangeMetrics() {
    if (_expanded) setState(() {});
  }

  _Panel _panel = _Panel.queue;
  bool _expanded = false;
  QueueChanged? _dragSnapshot;
  bool get _hasQueue => widget.queue.pending.isNotEmpty || widget.queue.paused;

  void _showGoal() {
    _panel = _Panel.goal;
    _expanded = true;
  }

  @override
  void didUpdateWidget(QueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.goalRequest != oldWidget.goalRequest && widget.goalRequest > 0) {
      _showGoal();
    } else if (switch (_panel) {
      _Panel.queue => !_hasQueue,
      _Panel.agents => widget.agents == null,
      _Panel.goal => widget.goal == null && widget.goalRequest == 0,
    }) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final queue = widget.queue;
    final size = UnumSize.composer(context);
    final status = widget.goal?.status;
    Widget pill(_Panel panel, String label, IconData icon, String caption, {bool warning = false}) {
      final open = _expanded && _panel == panel;
      return TRButton(
        key: ValueKey('${panel.name}-pill'),
        uiSize: size,
        intent: AppAction.panel(open: open, warning: warning),
        leading: Icon(icon),
        onPressed: () => setState(() {
          _panel = panel;
          _expanded = !open;
        }),
        child: Semantics(label: label, expanded: open, excludeSemantics: true, child: Text(caption)),
      );
    }

    final view = MediaQueryData.fromView(View.of(context));
    final visible = view.size.height - view.viewInsets.bottom - view.padding.vertical;
    // Keep a full touch target between the fieldset rails on short screens.
    final minimum =
        TRControlMetrics.heightOf(UnumSize.touch) +
        TRLayoutGap.surface +
        TRLayoutGap.surface +
        QueuePanel.gap;
    final height = (visible - TRMeasurements.measureLg).clamp(minimum, TRMeasurements.measureLg);
    return _MeasuredReveal(
      extent: widget.revealExtent,
      child: TextFieldTapRegion(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: TRDisclosureRegion(
                open: _expanded,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: height),
                        // Disclosure content disallows nested cards. The fieldset
                        // owns the shared rail and keeps its frame outside scrolling.
                        child: TRFieldset.filled(
                          children: [
                            Flexible(
                              // Only queued controls use compact composer density.
                              child: switch (_panel) {
                                _Panel.agents => SingleChildScrollView(primary: false, child: widget.agents),
                                _Panel.goal => SingleChildScrollView(primary: false, child: _goal(context)),
                                _Panel.queue => TRUiDensityScope(
                                  controlSize: size,
                                  child: _messages(context),
                                ),
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: QueuePanel.gap),
                  ],
                ),
              ),
            ),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: QueuePanel.gap,
              runSpacing: QueuePanel.gap,
              children: [
                if (_hasQueue)
                  pill(
                    _Panel.queue,
                    '${queue.paused ? l.chatQueuePaused : l.chatQueue} · ${queue.pending.length}',
                    queue.paused ? LucideIcons.circlePause : LucideIcons.listOrdered,
                    '${queue.pending.length}',
                    warning: queue.paused,
                  ),
                if (widget.agents != null)
                  pill(
                    _Panel.agents,
                    widget.awaitingApproval
                        ? '${l.agentsActive('${widget.activeCount}')} · ${l.statusWaiting}'
                        : l.agentsActive('${widget.activeCount}'),
                    widget.awaitingApproval ? LucideIcons.circleAlert : LucideIcons.bot,
                    '${widget.activeCount}',
                    warning: widget.awaitingApproval,
                  ),
                if (widget.goal != null || widget.goalRequest > 0)
                  pill(
                    _Panel.goal,
                    status == null ? l.chatGoal : '${l.chatGoal} · ${status.label(context)}',
                    switch (status) {
                      GoalStatus.completed => LucideIcons.circleCheck,
                      GoalStatus.paused => LucideIcons.circlePause,
                      GoalStatus.blocked => LucideIcons.circleAlert,
                      _ => LucideIcons.target,
                    },
                    l.chatGoal,
                    warning: status == GoalStatus.paused || status == GoalStatus.blocked,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _goal(BuildContext context) {
    final goal = widget.goal;
    final l = context.l10n;
    if (goal == null) return AppText.detail(l.goalEmpty);
    final onGoal = widget.onGoal;
    final resume = goal.status == GoalStatus.paused || goal.status == GoalStatus.blocked;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: QueuePanel.gap,
      children: [
        Semantics(liveRegion: true, child: AppText.label('${l.chatGoal} · ${goal.status.label(context)}')),
        AppText.selectableDetail(goal.objective),
        AppText.support(l.goalContinuations(goal.continuations)),
        if (goal.reason case final reason? when reason.isNotEmpty) AppText.detail(l.serverError(reason)),
        if (resume && !widget.canResumeGoal) AppText.support(l.goalBusy),
        Wrap(
          spacing: QueuePanel.gap,
          runSpacing: QueuePanel.gap,
          children: [
            if (goal.status == GoalStatus.active)
              TRButton(
                appearance: AppAction.alternative,
                leading: const Icon(LucideIcons.pause),
                onPressed: onGoal == null ? null : () => onGoal(GoalAction.pause),
                child: Text(l.commonPause),
              ),
            if (resume)
              TRButton(
                leading: const Icon(LucideIcons.play),
                onPressed: onGoal == null || !widget.canResumeGoal ? null : () => onGoal(GoalAction.resume),
                child: Text(l.commonResume),
              ),
            TRButton(
              appearance: AppAction.inlineRemoval,
              intent: AppAction.destructive,
              onPressed: onGoal == null ? null : () => onGoal(GoalAction.clear),
              child: Text(l.goalClear),
            ),
          ],
        ),
      ],
    );
  }

  Widget _messages(BuildContext context) {
    final queue = widget.queue;
    final onChange = widget.onChange;
    final items = queue.pending;
    // A wrapping resume command must scroll with the rows on short screens.
    return ReorderableListView.builder(
      primary: false,
      shrinkWrap: true,
      header: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!queue.paused)
            TRButton(
              appearance: AppAction.auxiliary,
              leading: const Icon(LucideIcons.pause),
              onPressed: onChange == null
                  ? null
                  : () => onChange(QueueChange(queue.revision, QueueAction.pause)),
              child: Text(context.l10n.chatPauseQueue),
            )
          else
            TRButton(
              multiline: true,
              onPressed: onChange == null
                  ? null
                  : () => onChange(QueueChange(queue.revision, QueueAction.resume)),
              child: Text(context.l10n.chatQueueResume, textAlign: TextAlign.center),
            ),
          if (items.isNotEmpty) const SizedBox(height: QueuePanel.gap),
        ],
      ),
      buildDefaultDragHandles: false,
      itemCount: items.length,
      itemBuilder: (context, index) => _row(context, items[index], index),
      onReorderStart: (_) => _dragSnapshot = queue,
      onReorderItem: (from, to) {
        if (from == to || !identical(queue, _dragSnapshot) || !identical(queue, widget.queue)) {
          return;
        }
        onChange?.call(QueueChange(queue.revision, QueueAction.move, id: items[from].id, index: to));
      },
    );
  }

  String _label(QueuedMessage item) =>
      item.text.isNotEmpty ? item.text : item.attachments.map((a) => a.name).join(', ');

  Widget _row(BuildContext context, QueuedMessage item, int index) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final steering = widget.running && !queue.paused;
    final names = item.attachments.map((a) => a.name).join(', ');
    void change(QueueAction action, {int? to}) =>
        onChange?.call(QueueChange(queue.revision, action, id: item.id, index: to));
    void edit() => change(QueueAction.beginEdit);
    void remove() => change(QueueAction.remove);
    final menu = MenuController();
    return Row(
      key: ValueKey(item.id),
      children: [
        if (queue.pending.length > 1)
          ReorderableDragStartListener(
            index: index,
            enabled: onChange != null,
            child: TRIconButton(
              label: '${l.chatQueueOptions} ${index + 1}',
              appearance: AppAction.auxiliary,
              icon: const Icon(LucideIcons.gripVertical),
              onPressed: onChange == null ? null : () => menu.open(),
            ),
          ),
        Expanded(
          child: TRContextMenu(
            skipTraversal: true,
            controller: menu,
            enabled: onChange != null,
            menuChildren: [
              if (!item.steer && steering)
                TRMenuItem(onPressed: () => change(QueueAction.steer), child: Text(l.chatSteer)),
              TRMenuItem(onPressed: edit, child: Text(l.commonEdit)),
              if (index > 0)
                TRMenuItem(
                  onPressed: () => change(QueueAction.move, to: index - 1),
                  child: Text(l.chatMoveUp),
                ),
              if (index + 1 < queue.pending.length)
                TRMenuItem(
                  onPressed: () => change(QueueAction.move, to: index + 1),
                  child: Text(l.chatMoveDown),
                ),
              TRMenuItem(onPressed: remove, child: Text(l.commonDelete)),
            ],
            child: TRNavigationRow(
              compact: true,
              alignToControl: true,
              disclosure: false,
              onPressed: onChange == null ? null : edit,
              label: Text(_label(item), maxLines: 1, overflow: TextOverflow.ellipsis),
              description: item.steer && steering
                  ? Text(l.chatSteerPending)
                  : names.isEmpty || item.text.isEmpty
                  ? null
                  : Text(names, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ),
        TRIconButton(
          appearance: AppAction.inlineRemoval,
          intent: AppAction.destructive,
          label: '${l.commonDelete} ${index + 1}',
          icon: const Icon(LucideIcons.trash2),
          onPressed: onChange == null ? null : remove,
        ),
      ],
    );
  }
}

/// Replaces the send controls in the composer slot. Editing cannot submit a turn.
class QueueEditor extends StatelessWidget {
  const QueueEditor({
    required this.item,
    required this.controller,
    required this.focus,
    required this.enabled,
    required this.onSave,
    required this.onCancel,
    required this.onStop,
    super.key,
  });
  final QueuedMessage item;
  final TextEditingController controller;
  final FocusNode focus;
  final bool enabled;
  final VoidCallback onSave, onCancel;
  final VoidCallback? onStop;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TextFieldTapRegion(
      child: TRCard(
        header: TRSectionHeader(
          title: l.chatQueueEdit,
          trailing: TRActionGroup(
            children: [
              if (onStop != null)
                TRIconButton(
                  label: l.chatStop,
                  icon: const Icon(LucideIcons.square),
                  appearance: AppAction.auxiliary,
                  onPressed: onStop,
                ),
              TRIconButton(
                label: l.commonCancel,
                icon: const Icon(LucideIcons.x),
                appearance: AppAction.cancel,
                onPressed: enabled ? onCancel : null,
              ),
            ],
          ),
        ),
        child: TRFlowColumn.related(
          children: [
            if (item.attachments.isNotEmpty)
              AppText.caption(item.attachments.map((a) => a.name).join(', '), truncate: true),
            ValueListenableBuilder(
              valueListenable: controller,
              builder: (context, value, _) => TRTextField(
                controller: controller,
                focusNode: focus,
                readOnly: !enabled,
                minLines: 1,
                maxLines: 5,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                trailingAction: TRFieldAction(
                  label: l.commonSave,
                  icon: LucideIcons.check,
                  onPressed: enabled && (value.text.trim().isNotEmpty || item.attachments.isNotEmpty)
                      ? onSave
                      : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Read after dock layout, before laying out history in the same frame.
class QueueRevealExtent {
  _RenderReveal? _box;
  // The composer column adds one gap only while this panel is present.
  double get height => _box == null ? 0 : _box!.height + QueuePanel.gap;
}

class _MeasuredReveal extends SingleChildRenderObjectWidget {
  const _MeasuredReveal({required this.extent, required super.child});
  final QueueRevealExtent? extent;

  @override
  _RenderReveal createRenderObject(BuildContext context) => _RenderReveal(extent);

  @override
  void updateRenderObject(BuildContext context, _RenderReveal renderObject) {
    renderObject.extent = extent;
  }
}

class _RenderReveal extends RenderProxyBox {
  _RenderReveal(this._extent);
  QueueRevealExtent? _extent;
  double height = 0;

  set extent(QueueRevealExtent? value) {
    if (_extent == value) return;
    if (_extent?._box == this) _extent?._box = null;
    _extent = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    height = size.height;
    _extent?._box = this;
  }

  @override
  void detach() {
    if (_extent?._box == this) _extent?._box = null;
    super.detach();
  }
}
