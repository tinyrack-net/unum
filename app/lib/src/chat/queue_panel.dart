import '../action_roles.dart';

import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show PipelineOwner, RenderProxyBox;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';

enum _Panel { queue, agents, browser, goal }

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
    this.requestingEdit = false,
    this.agents,
    this.browser,
    this.browserCount = 0,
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
  final Widget Function(VoidCallback dismiss)? agents;
  final Widget Function(VoidCallback dismiss)? browser;
  final int browserCount;
  final bool requestingEdit;
  final Goal? goal;
  final int goalRequest;
  final ValueChanged<GoalAction>? onGoal;
  final bool canResumeGoal;
  final int activeCount;
  final bool awaitingApproval;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  late final _panels = {for (final panel in _Panel.values) panel: TRPanelController()..addListener(_changed)};
  final _storage = PageStorageBucket();
  QueueChanged? _dragSnapshot;
  bool get _hasQueue => widget.queue.pending.isNotEmpty || widget.queue.paused;
  bool get _mobile => TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width);
  bool get _locked => widget.requestingEdit;

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (widget.goalRequest > 0) _requestGoal();
  }

  @override
  void didUpdateWidget(QueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.goalRequest != oldWidget.goalRequest && widget.goalRequest > 0) _requestGoal();
  }

  void _requestGoal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && !_locked) _panels[_Panel.goal]!.open();
  });

  @override
  void dispose() {
    for (final panel in _panels.values) {
      panel.dispose();
    }
    super.dispose();
  }

  /// One panel at a time, next to the editor.
  void _closeOthers(_Panel panel) {
    for (final MapEntry(:key, :value) in _panels.entries) {
      if (key != panel) value.close();
    }
  }

  ({Widget? title, Widget body}) _parts(BuildContext context, _Panel panel) {
    final l = context.l10n;
    final queue = widget.queue;
    final goal = widget.goal;

    switch (panel) {
      case _Panel.browser:
        return (
          title: Text('${l.settingsBrowser} · ${widget.browserCount}'),
          body: widget.browser!(() => _panels[panel]!.close()),
        );
      case _Panel.agents:
        return (title: null, body: widget.agents!(() => _panels[panel]!.close()));
      case _Panel.goal:
        return (
          title: Text(goal == null ? l.chatGoal : '${l.chatGoal} · ${goal.status.label(context)}'),
          body: _goal(context),
        );
      case _Panel.queue:
        final paused = queue.paused;
        final onChange = widget.onChange;
        final size = UnumSize.queueAction(context);
        final toggle = onChange == null
            ? null
            : () => onChange(QueueChange(queue.revision, paused ? QueueAction.resume : QueueAction.pause));
        return (
          title: TRSectionHeader(
            title: '${l.chatQueueTitle} · ${queue.pending.length}',
            trailing: paused
                ? TRButton(
                    uiSize: size,
                    appearance: AppAction.submit,
                    leading: const Icon(LucideIcons.play),
                    onPressed: toggle,
                    child: Text(l.commonResume),
                  )
                : TRIconButton(
                    uiSize: size,
                    appearance: AppAction.auxiliary,
                    icon: const Icon(LucideIcons.pause),
                    label: l.chatPauseQueue,
                    onPressed: toggle,
                  ),
          ),
          body: PageStorage(
            bucket: _storage,
            child: KeyedSubtree(key: const PageStorageKey('messages'), child: _messages(context)),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final queue = widget.queue;
    final size = UnumSize.composer(context);
    final goal = widget.goal;
    final status = goal?.status;
    Widget pill(_Panel panel, String label, IconData icon, String caption, {bool warning = false}) {
      final open = _panels[panel]!.isOpen;
      final list = panel == _Panel.queue;
      return TRAdaptivePanel(
        key: ValueKey(panel),
        controller: _panels[panel],
        // Keep row tooltips and the popover in the same navigator overlay.
        useRootOverlay: false,
        placement: TRLayerPlacement.topEnd,
        width: TRPanelWidth.large,
        locked: list && _locked,
        contentScrolls: list,
        onOpen: () => _closeOthers(panel),
        title: _parts(context, panel).title,
        triggerBuilder: (_, toggle) => TRButton(
          key: ValueKey('${panel.name}-pill'),
          uiSize: size,
          intent: AppAction.panel(open: open, warning: warning),
          leading: Icon(icon),
          onPressed: () {
            if (list || !_locked) toggle();
          },
          child: Semantics(label: label, expanded: open, excludeSemantics: true, child: Text(caption)),
        ),
        contentBuilder: (context) => _parts(context, panel).body,
        actionsBuilder: goal == null || panel != _Panel.goal
            ? null
            : (context, _) => _goalActions(context, goal),
      );
    }

    return _MeasuredReveal(
      extent: widget.revealExtent,
      child: TextFieldTapRegion(
        child: Wrap(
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
            if (widget.browser != null)
              pill(
                _Panel.browser,
                '${l.settingsBrowser} · ${widget.browserCount}',
                LucideIcons.globe,
                '${widget.browserCount}',
              ),
            if (widget.goal != null || widget.goalRequest > 0)
              pill(
                _Panel.goal,
                switch (status) {
                  null => l.chatGoal,
                  GoalStatus.completed => l.goalAchieved,
                  _ => '${l.chatGoal} · ${status.label(context)}',
                },
                switch (status) {
                  GoalStatus.completed => LucideIcons.check,
                  GoalStatus.paused => LucideIcons.circlePause,
                  GoalStatus.blocked => LucideIcons.circleAlert,
                  _ => LucideIcons.target,
                },
                l.chatGoal,
                warning: status == GoalStatus.paused || status == GoalStatus.blocked,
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

    final resume = goal.status == GoalStatus.paused || goal.status == GoalStatus.blocked;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: QueuePanel.gap,
      children: [
        AppText.selectableDetail(goal.objective),
        AppText.support(l.goalContinuations(goal.continuations)),
        if (goal.reason case final reason? when reason.isNotEmpty) AppText.detail(l.serverError(reason)),
        if (resume && !widget.canResumeGoal) AppText.support(l.goalBusy),
      ],
    );
  }

  Widget _goalActions(BuildContext context, Goal goal) {
    final l = context.l10n;
    final onGoal = widget.onGoal;
    final resume = goal.status == GoalStatus.paused || goal.status == GoalStatus.blocked;
    return TRActionGroup(
      alignment: WrapAlignment.end,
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
    );
  }

  Widget _messages(BuildContext context) {
    final queue = widget.queue;
    final items = queue.pending;
    return ReorderableListView.builder(
      primary: false,
      shrinkWrap: true,
      buildDefaultDragHandles: false,
      proxyDecorator: (child, index, animation) => _QueueDragPreview(child: child),
      itemCount: items.length,
      itemBuilder: (context, index) => _row(context, items[index], index),
      onReorderStart: (_) => _dragSnapshot = queue,
      onReorderItem: (from, to) {
        if (from == to || !identical(queue, _dragSnapshot) || !identical(queue, widget.queue)) {
          return;
        }
        widget.onChange?.call(QueueChange(queue.revision, QueueAction.move, id: items[from].id, index: to));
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
    final enabled = onChange != null;
    final size = UnumSize.queueAction(context);
    final status = queue.paused
        ? l.statusPaused
        : item.steer && steering
        ? l.chatSteerPending
        : l.chatQueueHint;
    final detail = names.isNotEmpty && item.text.isNotEmpty ? '$status · $names' : status;
    final up = enabled && index > 0;
    final down = enabled && index + 1 < queue.pending.length;
    void move(int offset) => change(QueueAction.move, to: index + offset);
    return Semantics(
      key: ValueKey(item.id),
      customSemanticsActions: {
        if (up) CustomSemanticsAction(label: l.chatMoveUp): () => move(-1),
        if (down) CustomSemanticsAction(label: l.chatMoveDown): () => move(1),
      },
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent || !HardwareKeyboard.instance.isAltPressed) {
            return KeyEventResult.ignored;
          }
          if (up && event.logicalKey == LogicalKeyboardKey.pageUp) {
            move(-1);
          } else if (down && event.logicalKey == LogicalKeyboardKey.pageDown) {
            move(1);
          } else {
            return KeyEventResult.ignored;
          }
          return KeyEventResult.handled;
        },
        child: TRNavigationRow(
          reorderHandle: queue.pending.length > 1
              ? (index: index, label: '${l.chatQueueReorder} ${index + 1}', uiSize: size)
              : null,
          uiSize: UnumSize.composer(context),
          compact: true,
          alignToControl: true,
          disclosure: false,
          enabled: enabled,
          onPressed: enabled ? edit : null,
          label: Text(_label(item), maxLines: 2, overflow: TextOverflow.ellipsis),
          description: Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis),
          revealActions: !_mobile,
          trailing: Builder(
            builder: (context) => Visibility(
              visible: context.dependOnInheritedWidgetOfExactType<_QueueDragPreview>() == null,
              maintainState: true,
              maintainAnimation: true,
              maintainSize: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!item.steer && steering)
                    TRIconButton(
                      uiSize: size,
                      appearance: AppAction.auxiliary,
                      icon: const Icon(LucideIcons.cornerUpLeft),
                      label: '${l.chatSteer} ${index + 1}',
                      onPressed: enabled ? () => change(QueueAction.steer) : null,
                    ),
                  _QueueDelete(
                    size: size,
                    label: '${l.commonDelete} ${index + 1}',
                    onPressed: enabled ? remove : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Keep the actual row and its reserved action width while dragging. This
// prevents line breaks and height changes on pickup and drop.
class _QueueDragPreview extends InheritedWidget {
  _QueueDragPreview({required Widget child}) : super(child: TRSurface.lifted(child: child));

  @override
  bool updateShouldNotify(_QueueDragPreview oldWidget) => false;
}

class _QueueDelete extends StatefulWidget {
  const _QueueDelete({required this.size, required this.label, required this.onPressed});
  final TRUiSize size;
  final String label;
  final VoidCallback? onPressed;
  @override
  State<_QueueDelete> createState() => _QueueDeleteState();
}

class _QueueDeleteState extends State<_QueueDelete> {
  bool hovered = false;
  bool focused = false;
  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovered = true),
    onExit: (_) => setState(() => hovered = false),
    child: Focus(
      canRequestFocus: false,
      includeSemantics: false,
      onFocusChange: (value) => setState(() => focused = value),
      child: TRIconButton(
        uiSize: widget.size,
        appearance: AppAction.inlineRemoval,
        intent: AppAction.queueRemoval(highlighted: widget.onPressed != null && (hovered || focused)),
        icon: const Icon(LucideIcons.trash2),
        label: widget.label,
        onPressed: widget.onPressed,
      ),
    ),
  );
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

  // A modal route reparents the keyed composer when its feedback anchor
  // leaves the tree. An unchanged RenderBox can reattach without layout.
  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _extent?._box = this;
  }

  @override
  void detach() {
    if (_extent?._box == this) _extent?._box = null;
    super.detach();
  }
}
