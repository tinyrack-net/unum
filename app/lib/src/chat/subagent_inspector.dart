part of 'chat_page.dart';

class _Inspector extends StatefulWidget {
  const _Inspector({
    super.key,
    required this.api,
    required this.approval,
    required this.conversation,
    required this.runs,
    required this.initial,
    required this.close,
    required this.toggle,
    required this.expanded,
  });
  final CoreApi api;
  final ValueNotifier<bool> approval;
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
  final opened = <String>{};
  StreamSubscription<SubagentRun>? subscription;
  late TranscriptController scroll;
  bool follow = true, failed = false;
  String? stopError;
  @override
  void initState() {
    super.initState();
    select(run);
  }

  void select(SubagentRun next) {
    if (subscription != null) {
      subscription!.cancel();
      if (scroll.hasClients && !follow) {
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
    follow = offset == null && next.active;
    scroll = TranscriptController(follow: () => follow, live: () => run.active);
    bool restored = false;
    final conversation = widget.conversation;
    final snapshots = conversation == null
        ? Stream.value(next)
        : widget.api.watchSubagent(conversation, next.id);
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
    super.dispose();
  }

  Future<void> stop() async {
    final id = run.id;
    try {
      await widget.api.stopSubagent(id);
    } on ApiException catch (e) {
      if (mounted && run.id == id) setState(() => stopError = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    scroll.reduceMotion = MediaQuery.disableAnimationsOf(context);
    return TRFloatingPane(
      keepTitle: true,
      header: TRPaneHeader(
        leading: TRIconButton(
          appearance: TRAppearance.ghost,
          label: l.commonBack,
          icon: Icon(widget.toggle == null ? LucideIcons.arrowLeft : LucideIcons.x),
          onPressed: widget.close,
        ),
        title: widget.runs.length == 1
            ? Text(run.title, maxLines: 1, overflow: TextOverflow.ellipsis)
            : TRSelect<String>.controlled(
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
        actions: [
          if (widget.toggle != null)
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: widget.expanded ? l.viewerRestore : l.viewerExpand,
              icon: Icon(widget.expanded ? LucideIcons.minimize : LucideIcons.maximize),
              onPressed: widget.toggle,
            ),
          if (widget.conversation != null && run.active)
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: l.agentsStop,
              icon: const Icon(LucideIcons.square),
              onPressed: stop,
            ),
        ],
      ),
      body: Builder(
        builder: (context) => Padding(
          padding: EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)),
          child: Column(
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: widget.approval,
                builder: (_, needed, _) => needed
                    ? TRButton(onPressed: widget.close, child: Text(l.statusWaiting))
                    : const SizedBox.shrink(),
              ),
              Expanded(
                child: Builder(
                  builder: (context) {
                    return NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (n.depth == 0 && n is UserScrollNotification) {
                          follow = n.metrics.extentAfter <= 1 && n.direction != ScrollDirection.forward;
                        }
                        return false;
                      },
                      child: SingleChildScrollView(
                        key: ObjectKey(scroll),
                        controller: scroll,
                        padding: const EdgeInsets.all(TRSpacing.large),
                        child: SelectionArea(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: TRSpacing.medium,
                            children: [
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
                              if (failed)
                                TRButton(
                                  onPressed: () => setState(() => select(run)),
                                  child: Text(l.routerRetry),
                                ),
                              if (stopError != null) TRText(l.serverError(stopError!)),
                              ...history(),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Keep the live tail in place when it finishes. Only a new visit to a
  // terminal run leads with the final report.
  Iterable<Widget> history() sync* {
    final summaryFirst = !widget.runs.firstWhere((r) => r.id == run.id).active;
    final last = run.activity.isEmpty ? 0 : run.responseOffset(run.activity.length - 1);
    final tail = run.response.substring(last).trim();
    final result = run.result?.trim() ?? '';
    final duplicate =
        tail.endsWith(result) ||
        (result.endsWith('…') && tail.startsWith(result.substring(0, result.length - 1)));
    final text = duplicate ? tail : [if (tail.isNotEmpty) tail, result].join('\n\n');
    final answer = StreamingReply(
      key: ValueKey('tail:${run.id}'),
      text: text,
      streaming: run.active,
      complete: !run.active,
    );
    if (summaryFirst && text.isNotEmpty) yield answer;
    if (run.task.isNotEmpty) yield TRText(run.task);
    var start = 0;
    for (final (i, step) in run.activity.indexed) {
      final end = run.responseOffset(i);
      if (end > start) {
        final message = run.response.substring(start, end).trim();
        if (message.isNotEmpty) yield StreamingReply(text: message, streaming: false, complete: false);
        start = end;
      }
      yield tool(i, step);
    }
    if (!summaryFirst && text.isNotEmpty) yield answer;
  }

  Widget tool(int i, Map<String, dynamic> step) {
    final id = '${run.id}:$i:${step['tool']}';
    final item = _ToolItem(
      id,
      step['tool'] as String,
      step['arguments'],
      ok: step['ok'] as bool?,
      output: step['output'] as String?,
    )..detailsOpen = opened.contains(id);
    return _ToolCall(
      item: item,
      duration: '',
      onChanged: (open) => setState(() {
        follow = false;
        if (open) {
          opened.add(id);
        } else {
          opened.remove(id);
        }
      }),
    );
  }
}
