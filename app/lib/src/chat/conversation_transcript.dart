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

  bool _answered(_Item? item) =>
      item is _RequestItem && (widget.responder == null || item.state is! RequestPending);

  /// One-line rows that stack at one pitch, whatever they stand for.
  bool _compact(_Item? item) =>
      item is _ToolItem || item is _RunItem || item is _SummaryItem || item is _WorkItem || _answered(item);

  /// Surfaces with an edge of their own. They need air on both sides.
  bool _framed(_Item? item) =>
      item is _ErrorItem ||
      item is _AttachmentItem ||
      item is _ImageItem ||
      item is _RequestItem && !_answered(item);

  @override
  void didUpdateWidget(_ConversationTranscript oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The open panel is a route of its own and follows new results explicitly.
    if (_panel case final panel?) {
      WidgetsBinding.instance.addPostFrameCallback((_) => panel.refresh());
    }
    if (!oldWidget.running || widget.running) return;
    // Folding moves everything below it. Only do so for a reader at the tail
    // who has not opened any of these steps.
    final turn = widget.items.skip(widget.items.lastIndexWhere((item) => item is _UserItem) + 1);
    final inspecting = _panel != null || _groupOpen(turn.toList());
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
      if (i == 0 || !_isStep(steps[i]) || !_isStep(steps[i - 1])) rows++;
    }
    if (rows < 2) return null;
    return (_works[calls.last] ??= _WorkItem())..steps = steps;
  }

  Widget _work(_WorkItem work, Map<_SummaryItem, int> durations) {
    final l = context.l10n;
    final steps = work.steps;
    final tools = steps.whereType<_ToolItem>();
    final runs = steps.whereType<_RunItem>();
    // Failed steps are part of the work, which went on to its answer.
    final running = runs.any((r) => r.run.active);
    Widget details() {
      final rows = <Widget>[];
      for (var i = 0; i < steps.length; i++) {
        final item = steps[i];
        final before = i > 0 && _compact(steps[i - 1]);
        if (i > 0 && !_compact(item) && !before) rows.add(const SizedBox(height: ChatLayout.withinTurnGap));
        if (_isStep(item)) {
          final group = <_Item>[item];
          while (_isStep(steps.elementAtOrNull(i + 1))) {
            group.add(steps[++i]);
          }
          if (group.length > 1 || item is! _SummaryItem) {
            rows.add(
              _group(
                group,
                durations,
                host: work,
                joinBefore: before,
                joinAfter: _compact(steps.elementAtOrNull(i + 1)),
              ),
            );
            continue;
          }
        }
        final after = _compact(steps.elementAtOrNull(i + 1));
        rows.add(switch (item) {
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
      pinnedInset: TRFloatingPane.topInsetOf(context),
      icon: LucideIcons.layers,
      label: '${l.chatWork} · ${l.chatActionCount('${tools.length + runs.length}')}',
      status: running ? TRChatToolStatus.running : TRChatToolStatus.succeeded,
      statusLabel: running ? l.chatRunning : l.chatDone,
      open: work.open,
      onOpenChange: (open) {
        _inspectActivity(work, open);
        setState(() => work.open = open);
      },
      details: Builder(builder: (_) => details()),
    );
  }

  // Groups the reader opened, by the first step at that time. The id survives
  // new snapshots, older pages and steps that arrive later.
  final _openGroups = <String>{};
  bool _groupOpen(List<_Item> steps) =>
      steps.any((step) => _openGroups.contains(_stepId(step)) || step is _SummaryItem && step.open);

  /// Everything done between two messages, whatever its kind, behind one line.
  Widget _group(
    List<_Item> steps,
    Map<_SummaryItem, int> durations, {
    _Item? host,
    bool live = false,
    bool joinBefore = false,
    bool joinAfter = false,
  }) => _StepGroup(
    key: host == null ? null : ValueKey('group-${_stepId(steps.first)}'),
    steps: steps,
    live: live,
    thinking: live && _thinking(steps.last),
    open: _groupOpen(steps),
    // Inside finished work the outer header is the one that stays in view.
    pinnedInset: host == null ? TRFloatingPane.topInsetOf(context) : null,
    joinBefore: joinBefore,
    joinAfter: joinAfter,
    onOpenChange: (open) {
      _inspectActivity(host ?? steps.first, open);
      setState(() {
        for (final step in steps) {
          _openGroups.remove(_stepId(step));
          if (step is _SummaryItem) step.open = false;
        }
        if (open) _openGroups.add(_stepId(steps.first)!);
      });
    },
    row: (step) => _step(
      step,
      steps,
      nested: true,
      thinking: live && identical(step, steps.last) && _thinking(step),
      seconds: durations[step],
    ),
  );

  Widget _step(
    _Item step,
    List<_Item> group, {
    bool nested = false,
    bool live = false,
    bool thinking = false,
    bool joinBefore = false,
    bool joinAfter = false,
    int? seconds,
  }) => _StepRow(
    key: ValueKey<String>(_stepId(step)!),
    item: step,
    nested: nested,
    live: live,
    thinking: thinking,
    seconds: seconds,
    joinBefore: joinBefore,
    joinAfter: joinAfter,
    onPressed: () {
      if (step is _RunItem) {
        _AgentTasks(
          session: widget.session,
          conversation: widget.conversation,
          approval: widget.approval,
          runs: [for (final item in group.whereType<_RunItem>()) item.run],
          live: widget.responder != null,
          onStopError: widget.onStopError,
        ).inspect(context, step.run);
      } else {
        unawaited(_openStep(_stepId(step)!));
      }
    },
  );

  _StepPanel? _panel;

  Future<void> _openStep(String id) async {
    FocusScope.of(context).unfocus();
    final panel = _panel = _StepPanel(_stepsAround, id);
    await showTRPanel<void>(
      context: context,
      size: TRDialogSize.large,
      title: _StepPanelTitle(panel),
      contentBuilder: (_) => _StepPanelBody(panel),
      actionsBuilder: (_) => _StepPanelActions(panel),
    );
    if (_panel == panel) _panel = null;
  }

  /// The readable steps between the same two messages as [id]. Runs have their
  /// own inspector. Read from the latest items, so an open panel stays live.
  List<_Item> _stepsAround(String id) {
    final items = widget.items;
    final at = mounted ? items.indexWhere((item) => _stepId(item) == id) : -1;
    if (at < 0) return const [];
    bool within(int i) =>
        i >= 0 &&
        i < items.length &&
        switch (items[i]) {
          final _AssistantItem item => !item.visible,
          _ThoughtItem() => true,
          final item => _isStep(item),
        };
    var start = at, end = at + 1;
    while (within(start - 1)) {
      start--;
    }
    while (within(end)) {
      end++;
    }
    final batches = {for (final item in items.whereType<_RunItem>()) item.run.batch};
    return [
      for (var i = start; i < end; i++)
        if (items[i] is _SummaryItem || items[i] is _ToolItem && !_hidden(i, items, batches)) items[i],
    ];
  }

  /// Calls already represented by their subagents or by the form they opened.
  static bool _hidden(int i, List<_Item> items, Set<String> batches) {
    final item = items[i];
    return item is _ToolItem &&
        (batches.contains(item.id) ||
            const {'ask_user', 'request_credential'}.contains(item.name) &&
                item.ok != false &&
                items.elementAtOrNull(i + 1) is _RequestItem);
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
    final rowKeys = <int, Key>{};
    final occurrences = <Object, int>{};
    void source(_Item item, int turn) {
      // Snapshot refreshes recreate items. A file may occur in multiple grids
      // in the same turn; count rows, not files or intervening tool calls.
      final Object id = switch (item) {
        _UserItem() => turn,
        _AttachmentItem(:final file) => (turn, file.id),
        _RequestItem(:final id) => id,
        _AssistantItem(:final identity) => identity ?? item,
        _ToolItem() || _RunItem() || _SummaryItem() => _stepId(item) ?? item,
        _ => item,
      };
      final base = (item.runtimeType, id);
      final occurrence = occurrences.update(base, (n) => n + 1, ifAbsent: () => 0);
      sources[children.length] = item;
      rowKeys[children.length] = ValueKey((base, occurrence));
    }

    final insetRows = <int>{};
    final raw = widget.items;
    final origin = widget.snapshotStart == null ? 0 : raw.indexOf(widget.snapshotStart!);
    final batchIds = {for (final item in raw.whereType<_RunItem>()) item.run.batch};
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
      } else if (_hidden(i, raw, batchIds)) {
        continue;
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
    final tail = items.lastOrNull;
    final tailIsLive =
        tail is _ToolItem ||
        _thinking(tail) ||
        grouped &&
            (tail is _RunItem ||
                _isStep(tail) &&
                    items.length - 1 != boundary &&
                    _isStep(items.elementAtOrNull(items.length - 2)));
    final progress = live && !tailIsLive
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
      source(item, turn);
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
        build = () => _work(item, durations);
      } else if (item is _AttachmentItem) {
        final files = [item.file];
        while (i + 1 < items.length && i + 1 != boundary && items[i + 1] is _AttachmentItem) {
          files.add((items[++i] as _AttachmentItem).file);
        }
        build = () => AttachmentGrid(api, files, onAttach: widget.onAttach);
      } else if (grouped &&
          _isStep(item) &&
          (item is! _SummaryItem || i + 1 != boundary && _isStep(items.elementAtOrNull(i + 1)))) {
        final steps = <_Item>[item];
        while (i + 1 != boundary && _isStep(items.elementAtOrNull(i + 1))) {
          final step = items[++i];
          steps.add(step);
          if (step case _ToolItem(savedPod: final saved?)) savedPods[saved.id] = saved;
        }
        final last = i == items.length - 1;
        final joinAfter = _compact(items.elementAtOrNull(i + 1)) || last && progress != null;
        build = () =>
            _group(steps, durations, live: live && last, joinBefore: joinBefore, joinAfter: joinAfter);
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
      if (savedPods.isNotEmpty && followingItem is! _RequestItem && !_isStep(followingItem)) {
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
      source(request, turn);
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
          sources[index] is _WorkItem ||
          child is _StepGroup ||
          child is _StepRow ||
          child is _TurnProgress ||
          child is SizedBox;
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
          rowKeys: rowKeys,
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
    if (next == null || next is _NoticeItem) return _framed(previous) ? ChatLayout.withinTurnGap : 0;
    final compact = _compact(previous), follows = _compact(next);
    if (compact && follows) return 0;
    if (_framed(previous) || _framed(next)) {
      // A compact row already brings part of the distance.
      return compact || follows ? ChatLayout.withinTurnGap : ChatLayout.taskOrRequestGap;
    }
    // Activity rows own their clearance to messages. An answered request has
    // no touch target to extend, so its clearance is a gap.
    if (_answered(previous) || _answered(next)) return ChatLayout.withinTurnGap;
    return compact || follows ? 0 : ChatLayout.withinTurnGap;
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
    _WorkItem() => const SizedBox.shrink(),
    _ToolItem() ||
    _RunItem() => _step(item, [item], live: streaming, joinBefore: joinBefore, joinAfter: joinAfter),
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
  const _Ticker({required this.builder, this.active = true});
  final Widget Function(DateTime) builder;

  /// Pausing keeps the subtree, so a spinner does not restart between calls.
  final bool active;
  @override
  State<_Ticker> createState() => _TickerState();
}

class _TickerState extends State<_Ticker> {
  Timer? _timer;
  void _update() {
    if (!widget.active) {
      _timer?.cancel();
      _timer = null;
    } else {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    }
  }

  @override
  void initState() {
    super.initState();
    _update();
  }

  @override
  void didUpdateWidget(_Ticker oldWidget) {
    super.didUpdateWidget(oldWidget);
    _update();
  }

  @override
  void dispose() {
    _timer?.cancel();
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

/// One line for adjacent steps. Requests, answers and screenshots stay in
/// transcript order and are never hidden inside a disclosure.
class _StepGroup extends StatelessWidget {
  const _StepGroup({
    super.key,
    required this.steps,
    required this.live,
    required this.thinking,
    required this.open,
    required this.onOpenChange,
    required this.row,
    this.pinnedInset,
    this.joinBefore = false,
    this.joinAfter = false,
  });
  final List<_Item> steps;

  /// The turn is still running and nothing follows this group yet.
  final bool live, thinking;
  final bool open, joinBefore, joinAfter;
  final double? pinnedInset;
  final ValueChanged<bool> onOpenChange;
  final Widget Function(_Item) row;

  @override
  Widget build(BuildContext context) {
    final active = steps
        .whereType<_ToolItem>()
        .where((s) => s.status == TRChatToolStatus.running)
        .firstOrNull;
    // Time the running call, not the turn: a turn can span hours of waiting
    // for the user before this call started. An open group shows the time on
    // the step itself.
    final timed = active != null && !open;
    return _Ticker(
      active: timed,
      builder: (now) =>
          _line(context, active, timed ? elapsed(active.startedAt, now, messages: context.l10n) : ''),
    );
  }

  Widget _line(BuildContext context, _ToolItem? active, String duration) {
    final l = context.l10n;
    final tools = steps.whereType<_ToolItem>();
    final runs = steps.whereType<_RunItem>();
    final cancelled =
        tools.where((s) => s.cancelled).length +
        runs.where((r) => _stepStatus(r) == TRChatToolStatus.denied).length;
    final denied = tools.where((s) => s.status == TRChatToolStatus.denied && !s.cancelled).length;
    // The agent reads a failure and carries on, so the group only names what
    // the user stopped. A failed step says so on its own row.
    final issues = [
      if (denied > 0) l.chatDeniedCount('$denied'),
      if (cancelled > 0) l.chatCancelledCount('$cancelled'),
    ];
    // Keep the last group active between calls, without changing the status
    // of the individual steps in its details.
    final working = live || active != null;
    final running = working || runs.any((r) => r.run.active);
    final finished = '${runs.where((r) => !r.run.active).length}/${runs.length}';
    final count = tools.isEmpty ? null : l.chatActionCount('${tools.length}');
    final current = active ?? steps.last;
    final label = thinking
        ? l.chatThinking
        : working && current is! _RunItem || steps.length == 1
        ? _stepLabel(l, current)
        : [
            ?count,
            if (runs.isNotEmpty) count == null ? l.agentsSummary(finished) : l.chatAgentCount(finished),
          ].join(' · ');
    return TRChatToolDisclosure(
      compact: true,
      pinnedInset: pinnedInset,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      icon: LucideIcons.layers,
      label: label,
      secondaryLabel: [
        if (working && current is! _RunItem && tools.length > 1) count!,
        if (duration.isNotEmpty) duration,
      ].join(' · '),
      issueLabel: issues.isEmpty ? null : issues.join(' · '),
      status: running ? TRChatToolStatus.running : TRChatToolStatus.succeeded,
      statusLabel: running ? l.chatRunning : l.chatDone,
      open: open,
      onOpenChange: onOpenChange,
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [for (final step in steps) row(step)],
      ),
    );
  }
}

/// A single call, subagent or thought. Its content opens above the transcript.
class _StepRow extends StatelessWidget {
  const _StepRow({
    super.key,
    required this.item,
    required this.onPressed,
    required this.nested,
    required this.live,
    required this.thinking,
    required this.joinBefore,
    required this.joinAfter,
    this.seconds,
  });
  final _Item item;
  final VoidCallback onPressed;
  final bool nested, live, thinking, joinBefore, joinAfter;
  final int? seconds;

  @override
  Widget build(BuildContext context) {
    final item = this.item;
    final l = context.l10n;
    final start = item is _ToolItem && item.status == TRChatToolStatus.running ? item.startedAt : null;
    return _Ticker(
      active: start != null,
      builder: (now) => _row(
        context,
        start != null
            ? elapsed(start, now, messages: l)
            : seconds == null
            ? ''
            : l.activitySeconds('$seconds'),
      ),
    );
  }

  Widget _row(BuildContext context, String duration) {
    final l = context.l10n;
    final item = this.item;
    final running = live || thinking;
    return TRChatToolDisclosure.action(
      nested: nested,
      joinBefore: joinBefore,
      joinAfter: joinAfter,
      icon: LucideIcons.wrench,
      label: thinking ? l.chatThinking : _stepLabel(l, item),
      // Only an opened group reveals what a step worked on.
      subject: nested && item is _ToolItem ? stepTarget(item.arguments) : null,
      secondaryLabel: duration,
      status: running ? TRChatToolStatus.running : _stepStatus(item),
      statusLabel: running ? l.chatRunning : _stepStatusLabel(l, item),
      onPressed: onPressed,
    );
  }
}
