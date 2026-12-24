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
      widget.following.value = false;
    }
  }

  int _inspection = 0;

  void _inspectActivity(bool opening) {
    if (widget.responder == null) return;
    final change = ++_inspection;
    // On the first frame an opening disclosure is still zero-height. Checking
    // atTail then would scroll the command out of view as its result grows.
    if (opening) widget.following.value = false;
    final duration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : TRMotion.normal;
    Duration? start;
    void afterLayout(Duration frame) {
      if (!mounted || change != _inspection || !widget.scroll.hasClients) return;
      start ??= frame;
      if (frame - start! < duration) {
        WidgetsBinding.instance.addPostFrameCallback(afterLayout);
        return;
      }
      // Collapse may restore the tail without dispatching a scroll event.
      if (widget.scroll.atTail) widget.following.value = true;
    }

    WidgetsBinding.instance.addPostFrameCallback(afterLayout);
  }

  Widget _batchCard(List<_RunItem> children) {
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
    return TRChatToolDisclosure(
      key: ValueKey('agent-history-${runs.first.batch}'),
      compact: true,
      icon: LucideIcons.bot,
      label: l.agentsSummary('${runs.length - active}/${runs.length}'),
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => l.chatRunning,
        TRChatToolStatus.failed => l.chatFailed,
        TRChatToolStatus.denied => l.chatCancelled,
        TRChatToolStatus.succeeded => l.chatDone,
      },
      open: children.first.open,
      onOpenChange: (open) {
        _inspectActivity(open);
        setState(() => children.first.open = open);
      },
      details: _AgentTasks(
        session: widget.session,
        conversation: widget.conversation,
        approval: widget.approval,
        runs: runs,
        live: widget.responder != null,
        onStopError: widget.onStopError,
      ),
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
    final children = <Widget>[
      if (widget.leading case final leading?) ...[leading, const SizedBox(height: TRLayoutGap.group)],
    ];
    final sources = <int, _Item>{};
    // Messages and standalone reply footers own separate body/action gutters.
    final insetRows = <int>{};
    // Tools that only exist to ask the user are shown as their request card.
    final current = widget.items.reversed.takeWhile((i) => i is! _UserItem);
    final waiting = current.any((i) => i is _RequestItem && i.state is RequestPending);
    final batches = <String, List<_RunItem>>{};
    for (final child in widget.items.whereType<_RunItem>()) {
      (batches[child.run.batch] ??= []).add(child);
    }
    final replaced = <_Item>{};
    for (var i = 1; i < widget.items.length; i++) {
      final call = widget.items[i - 1];
      if (call is _ToolItem &&
          widget.items[i] is _RequestItem &&
          const {'ask_user', 'request_credential'}.contains(call.name) &&
          call.ok != false) {
        replaced.add(call);
      }
    }
    final items = widget.items
        .where((i) => i is! _ToolItem || !batches.containsKey(i.id))
        .where((i) => i is! _RunItem || batches[i.run.batch]!.first == i)
        .where((i) => i is! _AssistantItem || i.visible)
        .where((i) => !replaced.contains(i))
        .toList();
    if (!widget.running &&
        items.isNotEmpty &&
        (items.last is _UserItem ||
            items.last is _ThoughtItem ||
            (items.last is _SummaryItem && (items.last as _SummaryItem).checkpoint == null))) {
      items.add(_NoticeItem(context.l10n.chatEmptyAnswer));
    }
    final live = widget.running && widget.online && !waiting;
    // Progress is the future tool row, not part of the preceding markdown.
    // Keep the same list index, gap and trailing actions before the first call.
    final progress = live && items.lastOrNull is! _ToolItem
        ? _TurnProgress(widget.activity, responding: items.lastOrNull is _AssistantItem)
        : null;
    final padding = ChatLayout.transcriptInsets(
      top: TRFloatingPane.topInsetOf(context),
      bottom: widget.bottomInset,
    );
    int? anchorIndex;
    var split = 0;
    // Once Unum has produced output, only the response footer offers regeneration.
    // Errors and command markers alone can accumulate across repeated retries.
    final newestUser = items.lastIndexWhere((i) => i is _UserItem);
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
    final answer = <String>[];
    final savedPods = <String, PodSummary>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item is _UserItem) {
        turn++;
        answer.clear();
      } else if (item is _AssistantItem) {
        answer.add(item.text);
      }
      if (item case _ToolItem(savedPod: final PodSummary saved)) {
        savedPods[saved.id] = saved;
      }
      final prev = i > 0 ? items[i - 1] : null;
      final anchored = item is _UserItem && turn == pages?.last;
      if (prev != null) {
        // The floating header is transparent. Keep the previous turn outside
        // the viewport while the new prompt rests at the normal top inset.
        final gap = _gap(prev, item);
        // Moving the reserved viewport must not shrink the preceding gap.
        final pageBreak = item is _UserItem && pages != null && turn >= pages.first && turn <= pages.last;
        children.add(SizedBox(height: pageBreak && gap < padding.top ? padding.top : gap));
      }
      if (identical(item, widget.snapshotStart)) split = children.length;
      if (anchored) anchorIndex = children.length;
      sources[children.length] = item;
      if (item is _UserItem || item is _AssistantItem) insetRows.add(children.length);
      if (item is _RunItem) {
        children.add(_batchCard(batches[item.run.batch]!));
      } else if (item is _AttachmentItem && i + 1 < items.length && items[i + 1] is _AttachmentItem) {
        final files = [item.file];
        // Never absorb the first row of the anchored snapshot into an older page.
        while (i + 1 < items.length &&
            !identical(items[i + 1], widget.snapshotStart) &&
            items[i + 1] is _AttachmentItem) {
          files.add((items[++i] as _AttachmentItem).file);
        }
        children.add(AttachmentGrid(api, files, onAttach: widget.onAttach));
      } else if (grouped && item is _ToolItem && i + 1 < items.length && items[i + 1] is _ToolItem) {
        final steps = [item];
        while (i + 1 < items.length && items[i + 1] is _ToolItem) {
          final step = items[++i] as _ToolItem;
          steps.add(step);
          if (step.savedPod case final saved?) savedPods[saved.id] = saved;
        }
        children.add(
          _Activity(steps: steps, liveTail: live && i == items.length - 1, onInspect: _inspectActivity),
        );
      } else {
        final next = i + 1 < items.length ? items[i + 1] : null;
        final endsTurn = item is _AssistantItem && item.report != null
            ? item.report!
            : next == null
            ? !widget.running
            : next is _UserItem;
        children.add(
          _buildItem(
            item,
            userActions: item is _UserItem
                ? widget.userActions?.call(turn, item, i == newestUser && unanswered)
                : null,
            endsTurn: endsTurn,
            latest: next == null,
            streaming: next == null && live,
            actions: endsTurn && turn >= 0 && item is _AssistantItem
                ? _actions(turn, answer.join('\n\n'), latest: i + 1 == items.length)
                : null,
          ),
        );
      }
      if (identical(item, widget.match)) {
        children.last = DecoratedBox(
          key: const ValueKey('transcript-match'),
          decoration: BoxDecoration(
            color: context.tinyrackTheme.surfaceSelected,
            borderRadius: const BorderRadius.all(TRRadii.large),
          ),
          child: children.last,
        );
      }
      final latest = i + 1 == items.length;
      // The approval follows the tool call in a persisted transcript. Keep the
      // result after both and outside the collapsible tool history.
      final followingItem = i + 1 < items.length ? items[i + 1] : null;
      if (savedPods.isNotEmpty && followingItem is! _RequestItem && followingItem is! _ToolItem) {
        children.add(const SizedBox(height: TRLayoutGap.group));
        children.add(
          TRNavigationGroup(
            children: [
              for (final pod in savedPods.values)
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
        children.add(SizedBox(height: _gap(item, null)));
        children.add(progress);
      }
      if (turn >= 0 &&
          !(latest && widget.rejected != null) &&
          (widget.responder != null || answer.isNotEmpty) &&
          (item is! _AssistantItem || (latest && progress != null)) &&
          (latest || items[i + 1] is _UserItem)) {
        insetRows.add(children.length);
        children.add(
          TRChatResponse(
            footer: ReplyActions(
              key: ValueKey(turn),
              child: latest && widget.running ? null : _actions(turn, answer.join('\n\n'), latest: latest),
            ),
          ),
        );
      }
    }
    if (items.isEmpty && progress != null) children.add(progress);
    // A drag that starts on an activity button must not extend a selection
    // into unrelated messages. Keep each message and result selectable.
    final rows = <Widget>[
      for (final (index, c) in children.indexed)
        _centered(
          insetRows.contains(index)
              ? _selectable(c)
              : TRChatInset(
                  child: c is _Activity || c is _TurnProgress || c is SizedBox ? c : _selectable(c),
                ),
        ),
    ];
    widget.scroll.reduceMotion = MediaQuery.disableAnimationsOf(context);
    final start = anchorIndex;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.deflate(padding).maxHeight;
        final content = start == null
            ? rows
            : [
                ...rows.take(start),
                // Grow into the reserved area first. Once full the transcript's
                // normal follow policy takes over; keep the space on completion.
                ConstrainedBox(
                  constraints: constraints
                      .deflate(padding)
                      .copyWith(minWidth: 0, maxWidth: double.infinity, maxHeight: double.infinity),
                  child: Column(mainAxisSize: MainAxisSize.min, children: rows.sublist(start)),
                ),
              ];
        final width = constraints.maxWidth.clamp(1.0, TRChatTypography.columnWidth).toDouble();
        final font = MediaQuery.textScalerOf(context).scale(TRChatTypography.body.fontSize!);
        final layout = (width, font, grouped);
        if (_layout != layout) {
          _layout = layout;
          _heights = Expando<TranscriptExtent>();
        }
        final extents = <TranscriptExtent>[
          for (var i = 0; i < content.length; i++)
            if (i == start)
              TranscriptExtent(available)
            else if (sources[i] case final item?)
              _heights[item] ??= TranscriptExtent(_estimate(item, width, font))
            else
              TranscriptExtent(switch (children[i]) {
                SizedBox(height: final height?) => height,
                _ => ChatLayout.estimatedRowOverhead,
              }),
        ];
        widget.scroll.page = start == null ? null : (row: extents[start], available: available);
        if (widget.itemStart == 0 && widget.snapshotStart == null) {
          widget.scroll.centeredEnd = null;
          return ListView.custom(
            controller: widget.scroll,
            padding: padding,
            childrenDelegate: TranscriptDelegate(content, extents),
          );
        }
        // Grow upward from the original snapshot. Its rows keep their scroll
        // coordinates even for unmeasured, variable-height pages and live deltas.
        const center = ValueKey('snapshot');
        final size = UnumSize.secondary(context);
        final inset = padding;
        final control = TRControlMetrics.heightOf(size);
        final header = inset.top + control + ChatLayout.historyControlGap;
        _checkHistory();
        return CustomScrollView(
          controller: widget.scroll,
          center: center,
          anchor: (inset.top / constraints.maxHeight).clamp(0.0, 1.0),
          slivers: [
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
                                  : null,
                            ),
                          ),
                  ),
                );
              },
            ),
            if (split > 0)
              SliverList(
                delegate: TranscriptDelegate(
                  content.sublist(0, split).reversed.toList(),
                  extents.sublist(0, split).reversed.toList(),
                ),
              ),
            SliverList(
              key: center,
              delegate: TranscriptDelegate(content.sublist(split), extents.sublist(split)),
            ),
            SliverLayoutBuilder(
              builder: (context, metrics) {
                widget.scroll.centeredEnd = widget.match == null
                    ? metrics.precedingScrollExtent +
                          inset.bottom +
                          inset.top -
                          metrics.viewportMainAxisExtent
                    : null;
                _checkHistory();
                return SliverToBoxAdapter(child: SizedBox(height: inset.bottom));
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
    if (previous is _UserItem) return ChatLayout.withinTurnGap;
    if (previous is _RequestItem || next is _RequestItem) return ChatLayout.taskOrRequestGap;
    if (previous is _ToolItem && next is _ToolItem) return 0;
    return ChatLayout.withinTurnGap;
  }

  Widget _buildItem(
    _Item item, {
    required bool endsTurn,
    required bool latest,
    required bool streaming,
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
      icon: LucideIcons.bookOpenText,
      label: summary.checkpoint == null
          ? context.l10n.chatThinkingSummary
          : context.l10n.chatCompacted(
              summary.checkpoint!.before.toString(),
              summary.checkpoint!.after.toString(),
            ),
      status: TRChatToolStatus.succeeded,
      statusLabel: summary.open ? context.l10n.chatHide : context.l10n.chatView,
      compactSuccess: true,
      open: summary.open,
      onOpenChange: (open) {
        _inspectActivity(open);
        setState(() => summary.open = open);
      },
      details: TRText(summary.text),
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
    final _RunItem child => _batchCard([child]),
    final _ToolItem tool => _Activity(steps: [tool], liveTail: streaming, onInspect: _inspectActivity),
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
    _NoticeItem(:final message) => TRChatStatusRow(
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
  const _TurnProgress(this.activity, {required this.responding});
  final TurnActivity? activity;
  final bool responding;

  @override
  Widget build(BuildContext context) => _Ticker(
    builder: (now) {
      final l = context.l10n;
      final label = responding && activity == null
          ? l.activityWritingAReply
          : progressLabel(activity, now, messages: l);
      return TRChatStatusRow.preparing(label: label, statusLabel: l.chatRunning);
    },
  );
}

/// Only adjacent calls share a line. Requests, answers and screenshots
/// stay in transcript order and are never hidden inside a disclosure.
class _Activity extends StatefulWidget {
  final bool liveTail;
  const _Activity({required this.liveTail, required this.steps, required this.onInspect});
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
      icon: LucideIcons.layers,
      label: !running ? '$count · ${title(current)}' : '$completed/${steps.length} · ${title(current)}',
      secondaryLabel: issues.isEmpty ? null : '· ${issues.join(' · ')}',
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
  });
  final bool inGroup;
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
    return TRChatToolDisclosure(
      compact: true,
      compactSuccess: true,
      open: inGroup ? item.disclosure.detailsOpen ?? false : item.disclosure.standaloneOpen,
      onOpenChange: onChanged,
      icon: d.icon,
      label: (item.name == 'read' || item.name == 'env_read_file') && file?.toLowerCase() == 'readme.md'
          ? l.factGuide
          : d.label,
      subject: inGroup ? file : null,
      secondaryLabel: !inGroup && file != null ? '· $file' : null,
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => duration.isEmpty ? context.l10n.chatRunning : duration,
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
