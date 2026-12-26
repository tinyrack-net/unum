part of 'chat_page.dart';

/// Displays a snapshot without opening a socket or binding a draft, composer,
/// model picker or any live request handlers.
class ReadOnlyTranscript extends StatefulWidget {
  const ReadOnlyTranscript({
    required this.session,
    required this.items,
    this.leading,
    this.itemStart = 0,
    this.turnStart = 0,
    this.older,
    super.key,
  });
  final int itemStart, turnStart;
  final Future<TranscriptPage> Function(int before)? older;
  final AppSession session;
  final List<TranscriptItem> items;
  final Widget? leading;
  @override
  State<ReadOnlyTranscript> createState() => _ReadOnlyTranscriptState();
}

class _ReadOnlyTranscriptState extends State<ReadOnlyTranscript> {
  final _following = ValueNotifier(false);
  late final _scroll = TranscriptController(follow: () => false, live: () => false);
  late final _items = widget.items.map(_fromTranscript).toList();
  late int _itemStart = widget.itemStart;
  late int _turnStart = widget.turnStart;
  _Item? _anchor;
  bool _loading = false, _failed = false;

  Future<void> _loadOlder() async {
    final read = widget.older;
    if (read == null || _itemStart == 0 || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await read(_itemStart);
      if (!mounted) return;
      if (page.items.isEmpty ||
          page.itemStart < 0 ||
          page.itemStart + page.items.length != _itemStart ||
          page.turnStart < 0 ||
          page.turnStart + page.items.whereType<UserItem>().length != _turnStart) {
        throw const FormatException('Invalid archive page');
      }
      // Keep the original rows and disclosure state in the centered sliver.
      _anchor ??= _items.firstOrNull;
      _items.insertAll(0, page.items.map(_fromTranscript));
      _itemStart = page.itemStart;
      _turnStart = page.turnStart;
    } on ApiException catch (e) {
      if (mounted && e.unauthorized) await widget.session.unauthorized();
      _failed = true;
    } on Exception {
      _failed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _following.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ConversationTranscript(
    session: widget.session,
    leading: widget.leading,
    items: _items,
    itemStart: _itemStart,
    turnStart: _turnStart,
    snapshotStart: _anchor,
    online: widget.older != null,
    loadingOlder: _loading,
    olderFailed: _failed,
    loadOlder: _loadOlder,
    scroll: _scroll,
    following: _following,
  );
}

/// Shared viewport. The host owns the data source and scroll lifetime.
class _ConversationTranscript extends StatefulWidget {
  const _ConversationTranscript({
    super.key,
    required this.session,
    required this.items,
    required this.scroll,
    required this.following,
    this.bottomInset = 0,
    this.itemStart = 0,
    this.turnStart = 0,
    this.snapshotStart,
    this.match,
    this.seeking = false,
    this.pendingRequests = const [],
    this.loadingOlder = false,
    this.olderFailed = false,
    this.loadOlder,
    this.running = false,
    this.online = false,
    this.pages,
    this.activity,
    this.responder,
    this.conversation,
    this.approval,
    this.onStopError,
    this.actions,
    this.userActions,
    this.onAttach,
    this.viewerAttach,
    this.sending,
    this.rejected,
    this.leading,
  });
  final AppSession session;
  final List<_Item> items;
  final TranscriptController scroll;
  final ValueNotifier<bool> following;
  final bool running, online;
  final double bottomInset;
  final int itemStart, turnStart;
  final _Item? snapshotStart, match;
  final bool seeking;
  final List<_RequestItem> pendingRequests;
  final bool loadingOlder, olderFailed;
  final VoidCallback? loadOlder;
  final _PageRange? pages;
  final TurnActivity? activity;
  final RequestResponder? responder;
  final String? conversation;
  final ValueNotifier<bool>? approval;
  final ValueChanged<String>? onStopError;
  final ValueChanged<ChatAttachment>? onAttach;
  final ViewerAttach? viewerAttach;
  final _UserItem? sending;
  final _UserItem? rejected;
  final Widget Function(int, _UserItem, bool)? userActions;
  final Widget Function(int, String, {required bool latest})? actions;
  final Widget? leading;
  @override
  State<_ConversationTranscript> createState() => _ConversationTranscriptState();
}

class _ConversationTranscriptState extends State<_ConversationTranscript> {
  // Item identity survives page prepends. A replacement snapshot or a new
  // layout gets fresh estimates; discarded items are not retained.
  var _heights = Expando<TranscriptExtent>();
  (double, double, bool)? _layout;

  // Keyed by the last call, which survives older pages and new snapshots.
  final _works = <String, _WorkItem>{};

  /// Calls of replies that ended while the reader was elsewhere or inspecting.
  final _unfolded = <String>{};

  static String? _callId(_Item item) => switch (item) {
    _ToolItem(:final id) => id,
    _RunItem(:final run) => run.id,
    _ => null,
  };

  /// Interim prose this long is likely a report, not a progress note.
  static const _longProse = 600;

  static bool _compact(_Item? item) =>
      item is _ToolItem || item is _RunItem || item is _SummaryItem || item is _WorkItem;

  @override
  void didUpdateWidget(_ConversationTranscript oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.running || widget.running) return;
    // Folding moves everything below it. Only do so for a reader at the tail
    // who has not opened any of these steps.
    final turn = widget.items.skip(widget.items.lastIndexWhere((item) => item is _UserItem) + 1);
    final inspecting = turn.any(
      (item) => switch (item) {
        _ToolItem(:final disclosure) => disclosure.expanded,
        _SummaryItem(:final open) || _RunItem(:final open) => open,
        _ => false,
      },
    );
    final reading = turn.map(_callId).nonNulls.any((id) => _works[id]?.open ?? false);
    if (widget.following.value && !inspecting && !reading) return;
    // Steps folded before a background report continued the reply stay folded.
    final steps = turn.toList();
    final folded = steps.lastIndexWhere((item) => _works.containsKey(_callId(item)));
    _unfolded.addAll(steps.skip(folded + 1).map(_callId).nonNulls);
  }

  /// A background report can continue a finished reply without a new prompt.
  /// Keep what was already folded behind its line while the rest is live.
  _WorkItem? _continued(List<_Item> turn) {
    final last = turn.lastIndexWhere((item) => _works.containsKey(_callId(item)));
    if (last < 0) return null;
    final answer = turn.indexWhere((item) => item is _AssistantItem, last);
    return answer < 0 ? null : _workOf(turn.sublist(0, answer + 1));
  }

  /// The steps to fold in one finished turn, or null to leave it as is.
  _WorkItem? _workOf(List<_Item> turn) {
    if (turn.any(
      (item) =>
          identical(item, widget.match) || item is _NoticeItem || item is _ErrorItem || item is _TaskItem,
    )) {
      return null;
    }
    bool step(_Item item) =>
        item is _AssistantItem ||
        item is _ToolItem ||
        item is _RunItem ||
        item is _ThoughtItem ||
        (item is _SummaryItem && item.checkpoint == null);
    final answer = turn.where(step).lastOrNull;
    // Without a closing answer the steps are all there is to read.
    if (answer is! _AssistantItem || answer.report != null) return null;
    final steps = [
      for (final item in turn)
        if (step(item) &&
            !identical(item, answer) &&
            !(item is _AssistantItem && item.text.length > _longProse))
          item,
    ];
    final calls = steps.map(_callId).nonNulls;
    if (calls.isEmpty || calls.any(_unfolded.contains)) return null;
    var rows = 0;
    for (var i = 0; i < steps.length; i++) {
      if (i == 0 || steps[i] is! _ToolItem || steps[i - 1] is! _ToolItem) rows++;
    }
    if (rows < 2) return null;
    return (_works[calls.last] ??= _WorkItem())..steps = steps;
  }

  Widget _work(_WorkItem work, Map<_RunItem, List<_RunItem>> agents, Map<_SummaryItem, int> durations) {
    final l = context.l10n;
    // Runs split by the layout seam are one batch again inside the fold.
    final runs = [for (final item in work.steps) ...?agents[item]];
    final steps = [
      for (final item in work.steps)
        if (item is! _RunItem || identical(item, runs.first)) item,
    ];
    final tools = work.steps.whereType<_ToolItem>();
    final failed =
        tools.where((s) => s.status == TRChatToolStatus.failed).length +
        runs.where((r) => r.run.status == 'failed').length;
    final status = runs.any((r) => r.run.active)
        ? TRChatToolStatus.running
        : failed > 0
        ? TRChatToolStatus.failed
        : TRChatToolStatus.succeeded;
    Widget details() {
      final rows = <Widget>[];
      for (var i = 0; i < steps.length; i++) {
        final item = steps[i];
        final before = i > 0 && _compact(steps[i - 1]);
        if (i > 0 && !_compact(item) && !before) rows.add(const SizedBox(height: ChatLayout.withinTurnGap));
        if (item is _ToolItem) {
          final group = [item];
          while (i + 1 < steps.length && steps[i + 1] is _ToolItem) {
            group.add(steps[++i] as _ToolItem);
          }
          rows.add(
            _Activity(
              key: ObjectKey(item),
              steps: group,
              liveTail: false,
              joinBefore: before,
              joinAfter: _compact(steps.elementAtOrNull(i + 1)),
              onInspect: (open) => _inspectActivity(work, open),
            ),
          );
          continue;
        }
        final after = _compact(steps.elementAtOrNull(i + 1));
        rows.add(switch (item) {
          _RunItem() => _agentActivity(runs, host: work, joinBefore: before, joinAfter: after),
          _AssistantItem(:final text) => _selectable(ChatMarkdown(text, transcript: true, muted: true)),
          _ => _buildItem(
            item,
            host: work,
            joinBefore: before,
            joinAfter: after,
            seconds: durations[item],
            endsTurn: false,
            latest: false,
            streaming: false,
          ),
        });
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
    }

    return TRChatToolDisclosure(
      key: ObjectKey(work),
      compact: true,
      compactSuccess: true,
      icon: LucideIcons.layers,
      label: l.chatWork,
      secondaryLabel: '· ${l.chatActionCount('${tools.length + runs.length}')}',
      issueLabel: failed > 0 ? l.chatFailedCount('$failed') : null,
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => l.chatRunning,
        TRChatToolStatus.failed => l.chatIncomplete,
        _ => l.chatDone,
      },
      open: work.open,
      onOpenChange: (open) {
        _inspectActivity(work, open);
        setState(() => work.open = open);
      },
      details: Builder(builder: (_) => details()),
    );
  }

  CoreApi get api => widget.session.api;
  Widget _actions(int turn, String text, {required bool latest}) =>
      widget.actions?.call(turn, text, latest: latest) ??
      TRChatInset.actions(
        child: CopyIconButton(text: text, label: context.l10n.chatCopyMessage),
      );
  @override
  void initState() {
    super.initState();
    widget.scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    widget.scroll.removeListener(_onScroll);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.session.groupTools, widget.session.pageTurns]),
    builder: (context, _) => ConversationGallery(
      session: widget.session,
      attach: widget.viewerAttach,
      conversation: widget.conversation,
      // Resolve only on tap, not on every streamed text delta.
      attachments: () sync* {
        for (final item in widget.items) {
          if (item is _UserItem && item != widget.rejected) yield* item.files;
          if (item is _AttachmentItem) yield item.file;
        }
      },
      child: _transcript(context, widget.session.groupTools.value),
    ),
  );

  bool _checkPending = false;
  bool _manualPage = false;

  void _loadManualPage() {
    // Opt into history rather than discarding a requested page on the next
    // live event. A collapsed page must not trigger another automatic read.
    _manualPage = true;
    widget.following.value = false;
    widget.loadOlder?.call();
  }

  // A whole page of calls may collapse to a single line. Do not keep
  // fetching history just to fill the viewport of a live conversation.
  bool get _manualHistory =>
      !widget.seeking &&
      (widget.following.value || _manualPage) &&
      widget.items.length >= _ChatPageState._tailRows;

  void _checkHistory() {
    if (_checkPending) return;
    _checkPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkPending = false;
      if (!mounted || !widget.scroll.hasClients) return;
      final pos = widget.scroll.position;
      if (!pos.hasContentDimensions || pos.viewportDimension <= 0) return;
      final height = pos.viewportDimension;
      if (widget.itemStart == 0 || !widget.online || widget.loadingOlder || widget.olderFailed) return;
      if (_manualHistory) return;
      final buffer = height * 0.5;
      if (widget.seeking ||
          pos.maxScrollExtent - pos.minScrollExtent < buffer ||
          pos.extentBefore < buffer.clamp(200.0, 600.0)) {
        widget.loadOlder?.call();
      }
    });
  }

  /// Only user scrolling should interrupt a return to the newest message.
  void _onScroll() {
    if (!widget.scroll.hasClients) return;
    final pos = widget.scroll.position;
    final atBottom = widget.scroll.atTail;
    if (pos.userScrollDirection == ScrollDirection.forward) _checkHistory();
    final byUser = pos.userScrollDirection != ScrollDirection.idle;
    if (!widget.running && widget.responder == null && !widget.following.value) return;
    if (atBottom && !widget.following.value && pos.userScrollDirection == ScrollDirection.reverse) {
      widget.following.value = true;
    } else if (!atBottom && widget.following.value && byUser) {
      _manualPage = false;
      widget.following.value = false;
    }
  }

  int _inspection = 0;

  void _inspectActivity(_Item row, bool opening) {
    final change = ++_inspection;
    if (_heights[row] case final extent?) widget.scroll.holdTop(extent);
    final live = widget.responder != null;
    // On the first frame an opening disclosure is still zero-height. Checking
    // atTail then would scroll the command out of view as its result grows.
    if (live && opening) widget.following.value = false;
    final duration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : TRMotion.normal;
    Duration? start;
    void afterLayout(Duration frame) {
      if (!mounted || change != _inspection || !widget.scroll.hasClients) return;
      start ??= frame;
      if (frame - start! < duration) {
        WidgetsBinding.instance.addPostFrameCallback(afterLayout);
        return;
      }
      widget.scroll.releaseTops();
      // Collapse may restore the tail without dispatching a scroll event.
      if (live && widget.scroll.atTail) widget.following.value = true;
    }

    WidgetsBinding.instance.addPostFrameCallback(afterLayout);
  }

  Widget _agentActivity(
    List<_RunItem> children, {
    _Item? host,
    bool joinBefore = false,
    bool joinAfter = false,
  }) {
    final runs = children.map((child) => child.run).toList();
    final active = runs.where((r) => r.active).length;
    final status = active > 0
        ? TRChatToolStatus.running
        : runs.any((r) => r.status == 'failed')
        ? TRChatToolStatus.failed
        : runs.any((r) => r.status != 'completed')
        ? TRChatToolStatus.denied
        : TRChatToolStatus.succeeded;
    final l = context.l10n;
    final tasks = _AgentTasks(
      session: widget.session,
      conversation: widget.conversation,
      approval: widget.approval,
      runs: runs,
      live: widget.responder != null,
      onStopError: widget.onStopError,
    );
    final key = ValueKey('agent-history-${runs.first.batch}');
    if (runs.length == 1) {
      return TRChatToolDisclosure.action(
        key: key,
        compact: true,
        compactSuccess: true,
        joinBefore: joinBefore,
        joinAfter: joinAfter,
        icon: LucideIcons.bot,
        label: runs.single.title,
        status: status,
        statusLabel: l.statusLabel(runs.single.status),
        onPressed: () => tasks.inspect(context, runs.single),
      );
    }
    return TRChatToolDisclosure(
      key: key,
      compact: true,
      compactSuccess: true,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      icon: LucideIcons.bot,
      label: l.agentsSummary('${runs.length - active}/${runs.length}'),
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => l.chatRunning,
        TRChatToolStatus.failed => l.chatFailed,
        TRChatToolStatus.denied => l.chatCancelled,
        TRChatToolStatus.succeeded => l.chatDone,
      },
      open: children.any((child) => child.open),
      onOpenChange: (open) {
        _inspectActivity(host ?? children.first, open);
        setState(() {
          for (final child in children) {
            child.open = open;
          }
        });
      },
      details: tasks,
    );
  }

  Widget _selectable(Widget child) {
    Widget wrap(Widget content) => SelectionArea(
      onSelectionChanged: (selection) {
        if (selection != null && selection.plainText.isNotEmpty) widget.following.value = false;
      },
      child: content,
    );
    // Flutter does not use the browser menu on Android or iOS.
    if (!kIsWeb ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      return wrap(child);
    }
    return _WebSelection(wrap: wrap, child: child);
  }

  Widget _transcript(BuildContext context, bool grouped) {
    // Build only a row plan here. In particular, action bars, joined answers,
    // request forms and selection scopes are created only for laid-out rows.
    final children = <Widget Function()>[];
    final gaps = <int, double>{};
    void gap(double height) {
      gaps[children.length] = height;
      children.add(() => SizedBox(height: height));
    }

    if (widget.leading case final leading?) {
      children.add(() => leading);
      gap(TRLayoutGap.group);
    }
    final sources = <int, _Item>{};
    final insetRows = <int>{};
    final raw = widget.items;
    final origin = widget.snapshotStart == null ? 0 : raw.indexOf(widget.snapshotStart!);
    // A reply can spawn several batches interleaved with tools or prose.
    // Keep one row at the first run without crossing a prompt or the sliver center.
    final agents = <_RunItem, List<_RunItem>>{};
    final batchIds = <String>{};
    List<_RunItem>? reply;
    for (var i = 0; i < raw.length; i++) {
      if (i == origin || raw[i] is _UserItem) reply = null;
      if (raw[i] case final _RunItem child) {
        batchIds.add(child.run.batch);
        reply ??= agents[child] = [];
        reply.add(child);
      }
    }
    // The center is a raw cursor, not necessarily a visible item. Map it
    // before filtering and never merge rows across it, even after prepends.
    var items = <_Item>[];
    final durations = <_SummaryItem, int>{};
    var boundary = 0;
    var newestUser = -1;
    var waiting = false;
    for (var i = 0; i < raw.length; i++) {
      if (i == origin) boundary = items.length;
      final item = raw[i];
      if (item is _UserItem) {
        newestUser = items.length;
        waiting = false;
      } else if (item is _RequestItem && item.state is RequestPending) {
        waiting = true;
      } else if (item is _AssistantItem && !item.visible) {
        continue;
      } else if (item is _ThoughtItem && i > 0 && i != origin) {
        // The duration follows its text. Show both as one row.
        if (raw[i - 1] case final _SummaryItem thought when thought.checkpoint == null) {
          durations[thought] = item.seconds;
          continue;
        }
      } else if (item is _RunItem && !agents.containsKey(item)) {
        continue;
      } else if (item is _ToolItem) {
        if (batchIds.contains(item.id)) continue;
        if (const {'ask_user', 'request_credential'}.contains(item.name) &&
            item.ok != false &&
            raw.elementAtOrNull(i + 1) is _RequestItem) {
          continue;
        }
      }
      items.add(item);
    }
    if (!widget.running &&
        items.isNotEmpty &&
        (items.last is _UserItem ||
            items.last is _ThoughtItem ||
            (items.last is _SummaryItem && (items.last as _SummaryItem).checkpoint == null))) {
      items.add(_NoticeItem(context.l10n.chatEmptyAnswer));
    }
    if (grouped) {
      final folded = <_Item>[];
      var center = -1, user = -1;
      for (var start = 0; start < items.length;) {
        var end = start + 1;
        while (end < items.length && items[end] is! _UserItem) {
          end++;
        }
        final live = widget.running && end == items.length;
        final turn = items.sublist(start, end);
        final work = (live ? null : _workOf(turn)) ?? _continued(turn);
        final steps = Set<_Item>.identity()..addAll(work?.steps ?? const []);
        for (var i = start; i < end; i++) {
          if (i == boundary) center = folded.length;
          if (i == newestUser) user = folded.length;
          if (!steps.contains(items[i])) {
            folded.add(items[i]);
          } else if (identical(items[i], work!.steps.last)) {
            folded.add(work);
          }
        }
        start = end;
      }
      boundary = center < 0 ? folded.length : center;
      newestUser = user;
      items = folded;
    }
    final pending = widget.pendingRequests.where((r) => r.state is RequestPending);
    final live = widget.running && widget.online && !waiting && pending.isEmpty;
    // Progress is the future tool row, not part of the preceding markdown.
    // Keep the same list index, gap and trailing actions before the first call.
    // Streaming reasoning is its own live row.
    final progress = live && items.lastOrNull is! _ToolItem && !_thinking(items.lastOrNull)
        ? _TurnProgress(
            widget.activity,
            responding: items.lastOrNull is _AssistantItem,
            joinBefore: _compact(items.lastOrNull),
          )
        : null;
    final padding = ChatLayout.transcriptInsets(
      top: TRFloatingPane.topInsetOf(context),
      bottom: widget.bottomInset,
    );
    int? anchorIndex;
    var split = 0;
    // Once Unum has produced output, only the response footer offers regeneration.
    // Errors and command markers alone can accumulate across repeated retries.
    final unanswered = !items
        .skip(newestUser + 1)
        .any(
          (item) =>
              item is _AssistantItem ||
              item is _ToolItem ||
              item is _RequestItem ||
              item is _RunItem ||
              item is _ImageItem ||
              item is _AttachmentItem,
        );
    final pages = widget.session.pageTurns.value ? widget.pages : null;
    var turn = widget.turnStart - 1;
    var answer = <_AssistantItem>[];
    final savedPods = <String, PodSummary>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item is _UserItem) {
        turn++;
        answer = [];
      } else if (item is _AssistantItem) {
        answer.add(item);
      }
      if (item case _ToolItem(savedPod: final PodSummary saved)) {
        savedPods[saved.id] = saved;
      }
      if (item is _WorkItem) {
        for (final step in item.steps.whereType<_ToolItem>()) {
          if (step.savedPod case final saved?) savedPods[saved.id] = saved;
        }
      }
      final prev = i > 0 ? items[i - 1] : null;
      final joinBefore = _compact(prev);
      final anchored = item is _UserItem && turn == pages?.last;
      if (prev != null) {
        // The floating header is transparent. Keep the previous turn outside
        // the viewport while the new prompt rests at the normal top inset.
        final space = _gap(prev, item);
        // Moving the reserved viewport must not shrink the preceding gap.
        final pageBreak = item is _UserItem && pages != null && turn >= pages.first && turn <= pages.last;
        gap(pageBreak && space < padding.top ? padding.top : space);
      }
      if (i == boundary && widget.snapshotStart != null) split = children.length;
      if (anchored) anchorIndex = children.length;
      sources[children.length] = item;
      if (item is _UserItem || item is _AssistantItem) insetRows.add(children.length);
      final number = turn;
      final parts = answer;
      // turnStart counts earlier prompts. A leading fragment belongs to
      // turnStart - 1, but cannot be copied as if it were a full answer.
      final partial = number < widget.turnStart && widget.itemStart > 0;
      Widget actions(bool latest) {
        if (partial && widget.actions == null) return const SizedBox.shrink();
        return _actions(number, partial ? '' : parts.map((part) => part.text).join('\n\n'), latest: latest);
      }

      late final Widget Function() build;
      if (item is _WorkItem) {
        build = () => _work(item, agents, durations);
      } else if (item is _RunItem) {
        final runs = agents[item]!;
        final joinAfter =
            _compact(items.elementAtOrNull(i + 1)) || (i + 1 == items.length && progress != null);
        build = () => _agentActivity(runs, joinBefore: joinBefore, joinAfter: joinAfter);
      } else if (item is _AttachmentItem) {
        final files = [item.file];
        while (i + 1 < items.length && i + 1 != boundary && items[i + 1] is _AttachmentItem) {
          files.add((items[++i] as _AttachmentItem).file);
        }
        build = () => AttachmentGrid(api, files, onAttach: widget.onAttach);
      } else if (grouped && item is _ToolItem) {
        final steps = [item];
        while (i + 1 < items.length && i + 1 != boundary && items[i + 1] is _ToolItem) {
          final step = items[++i] as _ToolItem;
          steps.add(step);
          if (step.savedPod case final saved?) savedPods[saved.id] = saved;
        }
        final tail = live && i == items.length - 1;
        final joinAfter = _compact(items.elementAtOrNull(i + 1));
        build = () => _Activity(
          steps: steps,
          liveTail: tail,
          joinBefore: joinBefore,
          joinAfter: joinAfter,
          onInspect: (open) => _inspectActivity(item, open),
        );
      } else {
        final next = items.elementAtOrNull(i + 1);
        final endsTurn = item is _AssistantItem && item.report != null
            ? item.report!
            : next == null
            ? !widget.running
            : next is _UserItem;
        final retry = i == newestUser && unanswered;
        final joinAfter = _compact(next) || (next == null && progress != null);
        build = () => _buildItem(
          item,
          joinBefore: joinBefore,
          joinAfter: joinAfter,
          seconds: durations[item],
          userActions: item is _UserItem ? widget.userActions?.call(number, item, retry) : null,
          endsTurn: endsTurn,
          latest: next == null,
          streaming: next == null && live,
          actions: endsTurn && number >= 0 && item is _AssistantItem ? actions(next == null) : null,
        );
      }
      children.add(build);
      final latest = i + 1 == items.length;
      // The approval follows the tool call in a persisted transcript. Keep the
      // result after both and outside the collapsible tool history.
      final followingItem = i + 1 < items.length ? items[i + 1] : null;
      if (savedPods.isNotEmpty && followingItem is! _RequestItem && followingItem is! _ToolItem) {
        gap(TRLayoutGap.group);
        final pods = savedPods.values.toList();
        children.add(
          () => TRNavigationGroup(
            children: [
              for (final pod in pods)
                TRNavigationRow(
                  leading: const Icon(LucideIcons.box),
                  label: Text(pod.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  description: Text(context.l10n.capsuleChatLink(pod.id)),
                  onPressed: () {
                    final route = Routes.capsule(pod.id);
                    final inSearch = GoRouterState.of(context).uri.path.startsWith('${Routes.search}/');
                    context.push(
                      inSearch ? '${Routes.search}$route' : route,
                      extra: CapsuleLaunch(pod.id, pod.revision),
                    );
                  },
                ),
            ],
          ),
        );
        savedPods.clear();
      }
      if (latest && progress != null) {
        gap(_gap(item, null));
        children.add(() => progress);
      }
      if (turn >= 0 &&
          !(latest && widget.rejected != null) &&
          (widget.responder != null || (!partial && answer.isNotEmpty)) &&
          (item is! _AssistantItem || (latest && progress != null)) &&
          // A prompt sent before any reply leaves no response to act on.
          (latest || item is! _UserItem) &&
          (latest || items[i + 1] is _UserItem)) {
        insetRows.add(children.length);
        children.add(
          () => TRChatResponse(
            footer: ReplyActions(
              key: ValueKey(number),
              child: latest && widget.running ? null : actions(latest),
            ),
          ),
        );
      }
    }
    if (items.isEmpty && progress != null) children.add(() => progress);
    // A drag that starts on an activity button must not extend a selection
    // into unrelated messages. Keep each message and result selectable.
    if (widget.snapshotStart != null && boundary == items.length) split = children.length;
    // Requests outside the loaded window have no transcript index. Keep
    // them reachable without inventing a turn or changing the last reply.
    for (final request in pending) {
      if (children.isNotEmpty) gap(ChatLayout.taskOrRequestGap);
      sources[children.length] = request;
      children.add(() => _buildItem(request, endsTurn: false, latest: false, streaming: false));
    }
    Widget row(int index) {
      Widget child = children[index]();
      if (widget.match != null && identical(sources[index], widget.match)) {
        child = DecoratedBox(
          key: const ValueKey('transcript-match'),
          decoration: BoxDecoration(
            color: context.tinyrackTheme.surfaceSelected,
            borderRadius: const BorderRadius.all(TRRadii.large),
          ),
          child: child,
        );
      }
      if (insetRows.contains(index)) return _centered(_selectable(child));
      final plain =
          sources[index] is _WorkItem || child is _Activity || child is _TurnProgress || child is SizedBox;
      return _centered(TRChatInset(child: plain ? child : _selectable(child)));
    }

    widget.scroll.reduceMotion = MediaQuery.disableAnimationsOf(context);
    final start = anchorIndex;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.deflate(padding).maxHeight;
        final width = constraints.maxWidth.clamp(1.0, TRChatTypography.columnWidth).toDouble();
        final font = MediaQuery.textScalerOf(context).scale(TRChatTypography.body.fontSize!);
        final layout = (width, font, grouped);
        if (_layout != layout) {
          _layout = layout;
          _heights = Expando<TranscriptExtent>();
        }
        final page = start == null ? null : TranscriptExtent(0);
        final extents = List.generate(children.length, (i) {
          final item = sources[i];
          final extent = item == null
              ? TranscriptExtent(gaps[i] ?? ChatLayout.estimatedRowOverhead)
              : _heights[item] ??= TranscriptExtent(_estimate(item, width, font));
          if (start != null && i >= start) page!.height += extent.height;
          return extent;
        });
        widget.scroll.page = page == null ? null : (row: page, available: available);
        TranscriptDelegate delegate({bool reverse = false}) => TranscriptDelegate(
          builder: row,
          extents: extents,
          split: split,
          reverse: reverse,
          prompt: start,
          page: page,
          onReverseResize: widget.scroll.reverseResized,
        );
        final centered = widget.itemStart != 0 || widget.snapshotStart != null;
        if (!centered) {
          widget.scroll.centeredEnd = null;
          if (widget.responder == null) {
            return ListView.custom(controller: widget.scroll, padding: padding, childrenDelegate: delegate());
          }
        }
        // Grow upward from the original snapshot. Its rows keep their scroll
        // coordinates even for unmeasured, variable-height pages and live deltas.
        const center = ValueKey('snapshot');
        final size = UnumSize.secondary(context);
        final inset = padding;
        final control = TRControlMetrics.heightOf(size);
        final header = inset.top + control + ChatLayout.historyControlGap;
        if (centered) _checkHistory();
        return CustomScrollView(
          controller: widget.scroll,
          center: centered ? center : null,
          anchor: centered ? (inset.top / constraints.maxHeight).clamp(0.0, 1.0) : 0,
          slivers: [
            if (!centered)
              SliverToBoxAdapter(child: SizedBox(height: inset.top))
            else
              SliverLayoutBuilder(
                builder: (context, metrics) {
                  _checkHistory();
                  return SliverToBoxAdapter(
                    child: SizedBox(
                      height: widget.itemStart == 0 ? inset.top : header,
                      child: widget.itemStart == 0
                          ? null
                          : Padding(
                              padding: EdgeInsets.only(top: inset.top, bottom: ChatLayout.historyControlGap),
                              child: Center(
                                child: widget.olderFailed
                                    ? TRButton(
                                        uiSize: size,
                                        appearance: AppAction.auxiliary,
                                        onPressed: widget.online ? widget.loadOlder : null,
                                        child: Text(context.l10n.routerRetry),
                                      )
                                    : widget.loadingOlder
                                    ? const TRSpinner()
                                    : _manualHistory
                                    ? TRButton(
                                        uiSize: size,
                                        appearance: AppAction.auxiliary,
                                        onPressed: widget.online ? _loadManualPage : null,
                                        child: Text(context.l10n.commonLoadMore),
                                      )
                                    : null,
                              ),
                            ),
                    ),
                  );
                },
              ),
            if (split > 0) SliverList(delegate: delegate(reverse: true)),
            SliverList(key: center, delegate: delegate()),
            SliverLayoutBuilder(
              builder: (context, metrics) {
                final bottom = inset.bottom + widget.scroll.pageSpace;
                if (centered) {
                  widget.scroll.centeredEnd = widget.match == null
                      ? metrics.precedingScrollExtent + bottom + inset.top - metrics.viewportMainAxisExtent
                      : null;
                  _checkHistory();
                }
                return SliverToBoxAdapter(child: SizedBox(height: bottom));
              },
            ),
          ],
        );
      },
    );
  }

  // Only used before first layout, never to constrain the actual row.
  double _estimate(_Item item, double width, double font) {
    final available = (width - 2 * TRChatInset.horizontal).clamp(1.0, width);
    if (item is _ImageItem && item.ratio != null && item.ratio! > 0) {
      return available.clamp(1.0, TRMeasurements.inlinePanelWidth) / item.ratio!;
    }
    final text = switch (item) {
      _AssistantItem(:final text) || _UserItem(:final text) || _TaskItem(:final text) => text,
      _ => null,
    };
    if (text == null) return ChatLayout.estimatedRowOverhead;
    final columns = (available / (font * .55)).floor().clamp(1, 1000);
    var lines = 0;
    for (final line in text.split('\n')) {
      lines += line.isEmpty ? 1 : (line.length / columns).ceil();
    }
    return lines * font * TRChatTypography.body.height! +
        ChatLayout.estimatedRowOverhead +
        (item is _UserItem ? TRControlMetrics.heightOf(UnumSize.secondary(context)) : 0) +
        (item is _AssistantItem ? ChatLayout.estimatedReplyExtra : 0);
  }

  double _gap(_Item previous, _Item? next) {
    if (next is _TaskItem || previous is _TaskItem) return ChatLayout.taskOrRequestGap;
    if (next is _UserItem) return ChatLayout.betweenTurnsGap;
    if (previous is _RequestItem || next is _RequestItem) return ChatLayout.taskOrRequestGap;
    // Compact rows own their clearance. So do the progress row (null) and the
    // notice that replaces it, which must not move the messages above.
    if (_compact(previous) || _compact(next) || next == null || next is _NoticeItem) return 0;
    if (previous is _UserItem) return ChatLayout.withinTurnGap;
    return ChatLayout.withinTurnGap;
  }

  bool _thinking(_Item? item) =>
      item is _SummaryItem && item.checkpoint == null && widget.activity?.phase == TurnPhase.reasoning;

  Widget _buildItem(
    _Item item, {
    required bool endsTurn,
    required bool latest,
    required bool streaming,
    _Item? host,
    bool joinBefore = false,
    bool joinAfter = false,
    int? seconds,
    Widget? actions,
    Widget? userActions,
  }) => switch (item) {
    _TaskItem(:final text) => _userBubble(Text(text)),
    _UserItem(:final text, :final files) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (files.isNotEmpty)
          TRChatInset(
            child: AttachmentGrid(
              api,
              files,
              alignment: WrapAlignment.end,
              onAttach: item == widget.rejected || item == widget.sending ? null : widget.onAttach,
            ),
          ),
        if (files.isNotEmpty && text.isNotEmpty) const SizedBox(height: TRLayoutGap.inline),
        if (text.isNotEmpty) TRChatInset(child: _userBubble(Text(text))),
        if (userActions != null || text.isNotEmpty)
          TRChatInset.actions(
            user: true,
            child: userActions ?? CopyIconButton(text: text, label: context.l10n.chatCopyMessage),
          ),
      ],
    ),
    _ThoughtItem(:final seconds) => TRChatStatusRow(
      label: '${context.l10n.chatThinking} · ${context.l10n.activitySeconds(seconds.toString())}',
      icon: LucideIcons.brain,
      status: TRChatToolStatus.succeeded,
    ),
    final _SummaryItem summary => TRChatToolDisclosure(
      compact: true,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      icon: summary.checkpoint == null ? LucideIcons.brain : LucideIcons.bookOpenText,
      label: streaming && _thinking(summary)
          ? context.l10n.chatThinking
          : summary.checkpoint == null
          ? [
              context.l10n.chatThoughtProcess,
              if (seconds != null) context.l10n.activitySeconds(seconds.toString()),
            ].join(' · ')
          : context.l10n.chatCompacted(
              summary.checkpoint!.before.toString(),
              summary.checkpoint!.after.toString(),
            ),
      status: streaming && _thinking(summary) ? TRChatToolStatus.running : TRChatToolStatus.succeeded,
      statusLabel: streaming && _thinking(summary)
          ? context.l10n.chatRunning
          : summary.open
          ? context.l10n.chatHide
          : context.l10n.chatView,
      compactSuccess: true,
      open: summary.open,
      onOpenChange: (open) {
        _inspectActivity(host ?? summary, open);
        setState(() => summary.open = open);
      },
      details: summary.checkpoint != null
          ? TRText(summary.text)
          : ValueListenableBuilder<String>(
              valueListenable: summary.live,
              // Model reasoning must not load remote images.
              builder: (_, text, _) => ChatMarkdown(text, localOnly: true, transcript: true, muted: true),
            ),
    ),
    _AssistantItem(:final live) => ValueListenableBuilder<String>(
      key: item.identity ?? ObjectKey(item),
      valueListenable: live,
      builder: (_, text, _) {
        final fresh = item.fresh;
        item.fresh = false;
        return StreamingReply(
          text: text,
          latest: latest,
          streaming: streaming,
          separateProgress: streaming,
          complete: endsTurn,
          actions: actions,
          fresh: fresh,
        );
      },
    ),
    _ErrorItem(:final message) => TRAlert(
      variant: TRStatusVariant.danger,
      icon: const Icon(LucideIcons.circleAlert),
      title: Text(context.l10n.commonSomethingWentWrong),
      description: Text(context.l10n.serverError(message)),
    ),
    final _RunItem child => _agentActivity([child]),
    _WorkItem() => const SizedBox.shrink(),
    final _ToolItem tool => _Activity(
      steps: [tool],
      liveTail: streaming,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      onInspect: (open) => _inspectActivity(tool, open),
    ),
    final _RequestItem r when widget.responder == null => ResolvedRequest(request: r.request, state: r.state),
    final _RequestItem r => AbsorbPointer(
      absorbing: !widget.online || r.responding,
      child: RequestCard(
        key: ValueKey((r.id, r.formVersion)),
        id: r.id,
        request: r.request,
        state: r.state,
        responder: widget.responder!,
      ),
    ),
    _AttachmentItem(:final file) => AttachmentGrid(api, [file], onAttach: widget.onAttach),
    _ImageItem(:final bytes, :final ratio) => _Screenshot(bytes: bytes, ratio: ratio),
    _CommandItem(:final text) => TRText(context.l10n.serverError(text)),
    _NoticeItem(:final message) => TRChatStatusRow.notice(
      label: message,
      status: TRChatToolStatus.denied,
      icon: LucideIcons.circleStop,
    ),
  };
}

// A scroll correction can evict a row in the same frame it was measured.
// Flutter web skips disposal of an HtmlElementView while create is pending.
// Mount the browser selection menu only for rows that survive layout.
class _WebSelection extends StatefulWidget {
  const _WebSelection({required this.child, required this.wrap});
  final Widget child;
  final Widget Function(Widget) wrap;
  @override
  State<_WebSelection> createState() => _WebSelectionState();
}

class _WebSelectionState extends State<_WebSelection> {
  // Preserve live reply, form and disclosure state when inserting the wrapper.
  final _content = GlobalKey();
  bool _ready = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final child = KeyedSubtree(key: _content, child: widget.child);
    return _ready ? widget.wrap(child) : child;
  }
}

/// Centers a column at the chat reading width and makes [child] fill it,
/// so content inside starts at the column's left edge instead of being
/// shrink-wrapped and centered.
Widget _centered(Widget child) => Center(
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: TRChatTypography.columnWidth),
    child: SizedBox(width: double.infinity, child: child),
  ),
);

Widget _userBubble(Widget content) => Align(
  alignment: Alignment.centerRight,
  child: FractionallySizedBox(
    widthFactor: 0.85,
    alignment: Alignment.centerRight,
    child: Align(
      alignment: Alignment.centerRight,
      child: TRChatUserBubble(maxWidth: TRMeasurements.overlayWidthMd, child: content),
    ),
  ),
);

class _Ticker extends StatefulWidget {
  const _Ticker({required this.builder});
  final Widget Function(DateTime) builder;
  @override
  State<_Ticker> createState() => _TickerState();
}

class _TickerState extends State<_Ticker> {
  late final Timer _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(DateTime.now());
}

class _TurnProgress extends StatelessWidget {
  const _TurnProgress(this.activity, {required this.responding, this.joinBefore = false});
  final bool joinBefore;
  final TurnActivity? activity;
  final bool responding;

  @override
  Widget build(BuildContext context) => _Ticker(
    builder: (now) {
      final l = context.l10n;
      final label = responding && activity == null
          ? l.activityWritingAReply
          : progressLabel(activity, now, messages: l);
      return TRChatStatusRow.preparing(label: label, statusLabel: l.chatRunning, joinBefore: joinBefore);
    },
  );
}

/// Only adjacent calls share a line. Requests, answers and screenshots
/// stay in transcript order and are never hidden inside a disclosure.
class _Activity extends StatefulWidget {
  final bool liveTail;
  const _Activity({
    super.key,
    required this.liveTail,
    required this.steps,
    required this.onInspect,
    this.joinBefore = false,
    this.joinAfter = false,
  });
  final bool joinBefore, joinAfter;
  final ValueChanged<bool> onInspect;
  final List<_ToolItem> steps;

  @override
  State<_Activity> createState() => _ActivityState();
}

class _ActivityState extends State<_Activity> {
  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    final active = steps.where((s) => s.status == TRChatToolStatus.running).firstOrNull;
    final grouped = steps.length > 1 || widget.liveTail;
    if (active == null || (grouped && !steps.first.disclosure.expanded)) {
      return _rows('');
    }
    // Time the running call, not the turn: a turn can span hours of waiting
    // for the user before this call started.
    return _Ticker(builder: (now) => _rows(elapsed(active.startedAt, now, messages: context.l10n)));
  }

  Widget _rows(String duration) {
    final steps = widget.steps;
    final first = steps.first;
    Widget call(_ToolItem step) => _ToolCall(
      key: ValueKey(step.id),
      item: step,
      duration: duration,
      inGroup: steps.length > 1 || widget.liveTail,
      joinBefore: widget.joinBefore,
      joinAfter: widget.joinAfter,
      onChanged: (open) => setState(() {
        widget.onInspect(open);
        first.disclosure.groupOpen = steps.length > 1 || widget.liveTail ? true : null;
        step.disclosure.detailsOpen = open;
      }),
    );
    if (steps.length == 1 && !widget.liveTail) return call(first);

    final active = steps.where((s) => s.status == TRChatToolStatus.running).firstOrNull;
    final failed = steps.where((s) => s.status == TRChatToolStatus.failed).length;
    final cancelled = steps.where((s) => s.cancelled).length;
    final denied = steps.where((s) => s.status == TRChatToolStatus.denied && !s.cancelled).length;
    final issues = [
      if (failed > 0) context.l10n.chatFailedCount(failed.toString()),
      if (denied > 0) context.l10n.chatDeniedCount(denied.toString()),
      if (cancelled > 0) context.l10n.chatCancelledCount(cancelled.toString()),
    ];
    // Keep the last group active between calls, without changing the status
    // of the individual operations in its details.
    final running = widget.liveTail || active != null;
    final status = running
        ? TRChatToolStatus.running
        : failed > 0
        ? TRChatToolStatus.failed
        : issues.isNotEmpty
        ? TRChatToolStatus.denied
        : TRChatToolStatus.succeeded;
    final count = context.l10n.chatActionCount(steps.length.toString());
    final completed = steps.where((s) => s.status != TRChatToolStatus.running).length;
    String title(_ToolItem s) => describeAction(s.name, s.arguments, messages: context.l10n).label;
    final current = active ?? steps.last;
    return TRChatToolDisclosure(
      compact: true,
      compactSuccess: true,
      joinBefore: widget.joinBefore,
      joinAfter: widget.joinAfter,
      icon: LucideIcons.layers,
      label: !running ? count : '$completed/${steps.length} · ${title(current)}',
      issueLabel: issues.isEmpty ? null : issues.join(' · '),
      status: status,
      statusLabel: running
          ? context.l10n.chatRunning
          : issues.isEmpty
          ? context.l10n.chatDone
          : context.l10n.chatIncomplete,
      open: first.disclosure.expanded,
      onOpenChange: (open) {
        widget.onInspect(open);
        setState(() => first.disclosure.groupOpen = open);
      },
      details: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: steps.map(call).toList()),
    );
  }
}

class _ToolCall extends StatelessWidget {
  const _ToolCall({
    super.key,
    required this.item,
    required this.onChanged,
    required this.duration,
    required this.inGroup,
    required this.joinBefore,
    required this.joinAfter,
  });
  final bool inGroup, joinBefore, joinAfter;
  final String duration;

  final ValueChanged<bool> onChanged;

  final _ToolItem item;

  @override
  Widget build(BuildContext context) {
    final d = describeAction(item.name, item.arguments, messages: context.l10n);
    final status = item.status;
    // Show the basename only inside an expanded group or a completed
    // file step. Never expose command text, page input or URLs in the rail.
    final path = switch ((item.name, item.arguments)) {
      ('env_read_file' || 'env_write_file' || 'read' || 'write', {'path': final String path}) => path,
      _ => null,
    };
    final basename = path?.split(RegExp(r'[/\\]')).last;
    final file =
        basename != null &&
            basename.isNotEmpty &&
            basename.length <= 255 &&
            !RegExp(r'[\x00-\x1f?#:\u202a-\u202e\u2066-\u2069]').hasMatch(path!)
        ? basename
        : null;
    final l = context.l10n;
    final secondary = [
      if (!inGroup && file != null) file,
      if (status == TRChatToolStatus.running && duration.isNotEmpty) duration,
    ];
    return TRChatToolDisclosure(
      compact: true,
      compactSuccess: true,
      nested: inGroup,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      open: inGroup ? item.disclosure.detailsOpen ?? false : item.disclosure.standaloneOpen,
      onOpenChange: onChanged,
      icon: d.icon,
      label: (item.name == 'read' || item.name == 'env_read_file') && file?.toLowerCase() == 'readme.md'
          ? l.factGuide
          : d.label,
      subject: inGroup ? file : null,
      secondaryLabel: secondary.isEmpty ? null : '· ${secondary.join(' · ')}',
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => context.l10n.chatRunning,
        TRChatToolStatus.failed => context.l10n.chatFailed,
        TRChatToolStatus.denied => item.cancelled ? context.l10n.chatCancelled : context.l10n.chatNotAllowed,
        _ => context.l10n.chatDone,
      },
      details: SelectionArea(
        child: ActionDetails(tool: item.name, arguments: item.arguments, output: item.output),
      ),
    );
  }
}
