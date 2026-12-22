part of 'chat_page.dart';

class _AgentTasks extends StatelessWidget {
  const _AgentTasks({
    required this.session,
    required this.conversation,
    required this.approval,
    required this.runs,
    required this.live,
    required this.onStopError,
  });
  final AppSession session;
  final String? conversation;
  final ValueNotifier<bool>? approval;
  final List<SubagentRun> runs;
  final bool live;
  final ValueChanged<String>? onStopError;

  @override
  Widget build(BuildContext host) {
    return SubagentList(
      key: ValueKey(runs.first.batch),
      runs: runs,
      onSelect: (run) {
        if (conversation == null && live) return;
        FocusScope.of(host).unfocus();
        showWorkspacePanel(
          host,
          (close, toggle, expanded) => _Inspector(
            key: ValueKey(run.id),
            session: session,
            conversation: conversation,
            runs: runs,
            initial: run,
            approval: approval,
            close: close,
            toggle: toggle,
            expanded: expanded,
          ),
        );
      },
      onStopAll: !live
          ? null
          : () async {
              try {
                await Future.wait([
                  for (final r in runs)
                    if (r.active) session.api.stopSubagent(r.id),
                ]);
              } on ApiException catch (e) {
                if (host.mounted) {
                  onStopError?.call(e.message);
                }
              }
            },
    );
  }
}

class _Inspector extends StatefulWidget {
  const _Inspector({
    super.key,
    required this.session,
    required this.approval,
    required this.conversation,
    required this.runs,
    required this.initial,
    required this.close,
    required this.toggle,
    required this.expanded,
  });
  final AppSession session;
  final ValueNotifier<bool>? approval;
  final String? conversation;
  final List<SubagentRun> runs;
  final SubagentRun initial;
  final VoidCallback close;
  final VoidCallback? toggle;
  final bool expanded;
  @override
  State<_Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<_Inspector> {
  late SubagentRun run = widget.initial;
  final offsets = <String, double>{};
  final tools = <String, _ToolItem>{};
  StreamSubscription<SubagentRun>? subscription;
  late TranscriptController scroll;
  final follow = ValueNotifier(false);
  bool failed = false;
  String? stopError;
  @override
  void initState() {
    super.initState();
    select(run);
  }

  void select(SubagentRun next) {
    if (subscription != null) {
      subscription!.cancel();
      if (scroll.hasClients && !follow.value) {
        offsets[run.id] = scroll.offset;
      } else {
        offsets.remove(run.id);
      }
      scroll.dispose();
    }
    run = next;
    failed = false;
    stopError = null;
    final offset = offsets[next.id];
    follow.value = false;
    scroll = TranscriptController(follow: () => follow.value, live: () => run.active);
    bool restored = false;
    final conversation = widget.conversation;
    final snapshots = conversation == null
        ? Stream.value(next)
        : widget.session.api.watchSubagent(conversation, next.id);
    subscription = snapshots.listen((value) {
      setState(() => run = value);
      if (!restored && offset != null) {
        restored = true;
        final current = scroll;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && current == scroll && current.hasClients) {
            current.jumpTo(offset.clamp(0.0, current.position.maxScrollExtent));
          }
        });
      }
    }, onError: (_) => setState(() => failed = true));
  }

  @override
  void dispose() {
    subscription?.cancel();
    scroll.dispose();
    follow.dispose();
    super.dispose();
  }

  Future<void> stop() async {
    final id = run.id;
    try {
      await widget.session.api.stopSubagent(id);
    } on ApiException catch (e) {
      if (mounted && run.id == id) setState(() => stopError = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;

    return TRFloatingPane(
      keepTitle: widget.runs.length > 1,
      header: TRPaneHeader.standard(
        leading: TRPaneLeading.icon(
          label: l.commonBack,
          icon: widget.toggle == null ? LucideIcons.arrowLeft : LucideIcons.x,
          onPressed: widget.close,
        ),
        title: widget.runs.length == 1
            ? TRPaneTitle.text(run.title)
            : TRPaneTitle.custom(
                TRSelect<String>.controlled(
                  appearance: TRFieldAppearance.ghost,
                  value: run.id,
                  placeholder: l.settingsSubagents,
                  items: [for (final r in widget.runs) TRSelectItem(value: r.id, label: r.title)],
                  onValueChange: (id) {
                    if (id != null && id != run.id) {
                      setState(() => select(widget.runs.firstWhere((r) => r.id == id)));
                    }
                  },
                ),
              ),
        paneActions: [
          if (widget.toggle != null)
            TRPaneAction(
              iconOnly: true,
              label: widget.expanded ? l.viewerRestore : l.viewerExpand,
              icon: widget.expanded ? LucideIcons.minimize : LucideIcons.maximize,
              onPressed: widget.toggle,
            ),
          if (widget.conversation != null && run.active)
            TRPaneAction(iconOnly: true, label: l.agentsStop, icon: LucideIcons.square, onPressed: stop),
        ],
      ),
      body: _ConversationTranscript(
        key: ObjectKey(scroll),
        session: widget.session,
        scroll: scroll,
        following: follow,
        running: run.active,
        online: true,
        items: history().toList(),
        leading: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            if (widget.approval case final approval?)
              ValueListenableBuilder<bool>(
                valueListenable: approval,
                builder: (_, needed, _) => needed
                    ? TRButton(onPressed: widget.close, child: Text(l.statusWaiting))
                    : const SizedBox.shrink(),
              ),
            TRText(
              '${l.statusLabel(run.status)} · ${run.model} · ${l.agentsStepCount(run.steps)}',
              color: TRTextColor.muted,
            ),
            if (run.inputTokens + run.outputTokens > 0)
              TRText(
                l.agentsTokenUsage(
                  run.estimated ? l.agentsEstimatedTokens : l.agentsTokenLabel,
                  '${run.inputTokens}',
                  '${run.outputTokens}',
                ),
                variant: TRTextVariant.caption,
                color: TRTextColor.muted,
              ),
            if (failed) TRButton(onPressed: () => setState(() => select(run)), child: Text(l.routerRetry)),
            if (stopError != null) TRText(l.serverError(stopError!)),
          ],
        ),
      ),
    );
  }

  Iterable<_Item> history() sync* {
    if (run.task.isNotEmpty) yield _TaskItem(run.task);
    var start = 0;
    for (final (i, step) in run.activity.indexed) {
      final end = run.responseOffset(i);
      if (end > start) {
        final message = run.response.substring(start, end).trim();
        if (message.isNotEmpty) {
          yield _AssistantItem(message, identity: ValueKey('step:${run.id}:$i'), report: false);
        }
        start = end;
      }
      yield tool(i, step);
    }
    final tail = run.response.substring(start).trim();
    final result = run.result?.trim() ?? '';
    final duplicate =
        tail.endsWith(result) ||
        (result.endsWith('…') && tail.startsWith(result.substring(0, result.length - 1)));
    final text = duplicate ? tail : [if (tail.isNotEmpty) tail, result].join('\n\n');
    if (text.isNotEmpty) {
      yield _AssistantItem(text, identity: ValueKey('tail:${run.id}'), report: !run.active);
    }
  }

  _ToolItem tool(int i, Map<String, dynamic> step) {
    final id = '${run.id}:$i:${step['tool']}';
    final item = _ToolItem(
      id,
      step['tool'] as String,
      step['arguments'],
      ok: step['ok'] as bool?,
      output: step['output'] as String?,
    );
    final previous = tools[id];
    item.detailsOpen = previous?.detailsOpen ?? false;
    item.groupOpen = previous?.groupOpen;
    return tools[id] = item;
  }
}
