import '../action_roles.dart';
import '../control_sizes.dart';
import '../queries.dart';
import '../device/window_frame.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../core_client.dart';
import '../widgets.dart';
import '../connection_monitor.dart';
import '../pages/home_shell.dart';
import '../pages/project_dialog.dart';
import '../overlay_history_stub.dart' if (dart.library.js_interop) '../overlay_history_web.dart';
import '../router.dart';
import '../pages/settings_page.dart' show SettingsCategory;
import '../session.dart';
import '../demo/demo_files.dart';
import '../demo/demo_session.dart';
import '../loading.dart';
import 'activity.dart';
import 'action_facts.dart';
import 'subagent_list.dart';
import 'commands.dart';
import 'attachments.dart';
import 'drafts.dart';
import 'edit_message.dart';
import '../files/viewer.dart';
import '../text_roles.dart';
import 'context_meter.dart';
import 'context_state.dart';

import 'browser_dock.dart';
import 'file_drop.dart';
import 'paste.dart';

import 'package:flutter/services.dart' show HardwareKeyboard;

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey, KeyEvent;

import 'chat_layout.dart';
import 'chat_markdown.dart';
import 'streaming_reply.dart';
import 'frame_buffer.dart';
import 'transcript_scroll.dart';
import 'transcript_extent.dart';
import 'request_card.dart';
import 'result_visibility.dart';
import 'chat_setup.dart';
import 'queue_panel.dart';

part 'step_panel.dart';
part 'subagent_inspector.dart';
part 'transcript_items.dart';
part 'recent_transcripts.dart';
part 'conversation_transcript.dart';

enum _Link { connecting, online, offline }

/// One conversation (or a new chat when [conversationId] is null).
///
/// The page owns one socket for its lifetime. Switching conversations sends
/// `open` on the same socket; the server replays the transcript and, when a
/// turn is still running, keeps streaming it.
class ChatPage extends StatefulWidget {
  const ChatPage({
    required this.session,
    required this.conversationId,
    this.projectId,
    this.searchIndex,
    this.fromSearch = false,
    super.key,
  });

  final AppSession session;
  final String? conversationId;

  /// Zero-based item index in the full transcript, before grouping or filtering.
  final int? searchIndex;
  final bool fromSearch;

  /// For a new chat: the project it starts in (null for a global chat).
  final String? projectId;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> implements RequestResponder {
  final _browserChanges = StreamController<void>.broadcast();
  final _approvalNeeded = ValueNotifier(false);
  final _items = <_Item>[];
  int _itemStart = 0, _turnStart = 0;
  _Item? _snapshotStart;
  // The socket page is cached in full, independently of its layout origin.
  int? _origin;
  _Item? get _layoutStart {
    if (_origin case final index?) {
      final start = _snapshotStart == null ? 0 : _items.indexOf(_snapshotStart!);
      if (start >= 0 && start + index < _items.length) return _items[start + index];
    }
    return _snapshotStart;
  }

  _Item? _match;
  bool _seeking = false;

  void _seekMatch() {
    _match = null;
    _seeking = false;
    final index = widget.searchIndex;
    if (index == null || index < 0 || !_synced || _open == null) return;
    if (index < _itemStart) {
      _seeking = true;
      return;
    }
    final item = _items.elementAtOrNull(index - _itemStart);
    if (item is! _UserItem && !(item is _AssistantItem && item.visible)) return;
    // Rebase the centered slivers at the match, not an estimated pixel offset.
    // The row need not have been laid out (or even built) before navigation.
    _match = item;
    _pages = null;
    _following.value = false;
    _scroll.restoreOffset = null;
  }

  _PageRead? _olderRequest;
  final _index = _TranscriptIndex();

  // Keep an amortized tail, not a growing list for the lifetime of the socket.
  // A reader, search or bookmark owns its exact coordinates until it returns
  // to the tail. Pending forms move into a separate, non-positional list.
  static const _tailRows = 128;
  static const _trimAt = _tailRows + 64;

  int? _tailOrigin() {
    final prompt = _items.lastIndexWhere((item) => item is _UserItem);
    final start = _items.length - 24;
    final index = start > prompt ? _sendStart(start, prompt + 1) : prompt;
    return index > 0 ? index : null;
  }

  // Rows never merge across a layout seam. Move it before the call that sent
  // these files, so one send stays one gallery.
  int _sendStart(int index, int first) {
    if (_items[index] is! _AttachmentItem) return index;
    var start = index;
    while (start > first && _items[start - 1] is _AttachmentItem) {
      start--;
    }
    if (start > first) {
      if (_items[start - 1] case _ToolItem(name: 'file_send')) start--;
    }
    return start;
  }

  void _trimTail() {
    if (_items.length <= _trimAt || !_following.value || _seeking || _restoring != null || _open == null) {
      return;
    }
    var count = _items.length - _tailRows;
    // Keep a disclosure and its replacement request or sibling runs together
    // whenever the group fits. Older pages may still split them.
    final first = _items[count];
    if (first is _RequestItem && _items[count - 1] is _ToolItem) count--;
    if (first is _AttachmentItem) count = _sendStart(count, 1);
    if (first is _RunItem) {
      while (count > 1) {
        final prev = _items[count - 1];
        if (prev is! _RunItem || prev.run.batch != first.run.batch) break;
        count--;
      }
      final call = _items[count - 1];
      if (count > 1 && call is _ToolItem && call.id == first.run.batch) count--;
    }
    final dropped = _items.take(count);
    _itemStart += dropped.storedCount;
    _turnStart += dropped.whereType<_UserItem>().length;
    dropped.forEach(_index.forget);
    _items.removeRange(0, count);
    _snapshotStart = null;
    _match = null;
    _origin = _tailOrigin();
    _olderRequest = null;
    _olderFailed = false;
  }

  bool _olderFailed = false;
  _Link _link = _Link.connecting;
  late final _scroll = TranscriptController(
    follow: () => _following.value,
    live: () => _running && _items.lastOrNull is _AssistantItem,
  );
  final _following = ValueNotifier(true);
  final _showJump = ValueNotifier(false);

  // Inspection and text selection can pause following even at the tail.
  void _updateJump() {
    _showJump.value = !_following.value && !_scroll.atTail;
    if (_following.value) {
      _frameBuffer.resumeFollowing();
    } else if (_running &&
        _scroll.hasClients &&
        _scroll.position.userScrollDirection != ScrollDirection.idle) {
      _frameBuffer.readingScroll();
    }
  }

  // Only a live question gets a viewport; history opens at its real end.
  // The absolute user turn survives object replacement and older-page inserts.
  // This is layout state, independent of whether the reader is following.
  _PageRange? _pages;
  void _startPage(int turn) {
    final previous = _pages;
    _pages = (first: previous != null && previous.last + 1 == turn ? previous.first : turn, last: turn);
  }

  int get _nextTurn => _turnStart + _items.whereType<_UserItem>().length;
  bool _running = false;
  TurnActivity? _activity;

  ChatConnection? _conn;
  StreamSubscription<CoreEvent>? _sub;

  late final _store = widget.session.drafts;
  late ChatDraft _current;
  DraftAttachments get _draft => _current.files;
  ({ChatDraft draft, _UserItem item, String original, int turn})? _sending;
  // A route can change before the socket acknowledges the send. Keep only
  // its layout metadata, never an optimistic transcript preview.
  ({String id, _PageRange pages})? _departedSend;
  // Local rejections never enter the paged transcript or its turn numbering.
  ({_UserItem item, String original, _ErrorItem error})? _rejected;
  bool _stopping = false;
  QueueChanged _queue = const QueueChanged(0, false, []);
  Goal? _goal;
  int _goalRequest = 0;
  bool get _goalBusy => _running || _queue.pending.isNotEmpty;
  bool get _queueing => _running || _queue.pending.isNotEmpty || _queue.paused;
  ({ChatDraft draft, QueuedMessage message, int turn})? _adding;
  bool _checkingAdd = false;

  void _finishAdd({required bool accepted, bool update = true}) {
    final pending = _adding;
    if (pending == null) return;
    _adding = null;
    _checkingAdd = false;
    pending.draft.finish(accepted: accepted);
    if (!accepted && update && pending.draft == _current) _input.value = _current.value;
  }

  // A lost ack is ambiguous: look for the UUID in the reopened queue or
  // the submitted content in new user turns. Never resend automatically.
  void _checkApplied(Opened snapshot) {
    final pending = _adding;
    if (!_checkingAdd || pending == null || pending.draft != _current) return;
    final message = pending.message;
    final offset = pending.turn - snapshot.turnStart;
    for (final user in snapshot.items.whereType<UserItem>().skip(offset < 0 ? 0 : offset)) {
      if (user.text == message.text &&
          user.attachments.length == message.attachments.length &&
          user.attachments.indexed.every((e) => e.$2.id == message.attachments[e.$1].id)) {
        _finishAdd(accepted: true);
        return;
      }
    }
  }

  // Keep the normal draft (including selection and files) entirely separate.
  // Wait for the socket reservation before presenting an editable field.
  final _editInput = TextEditingController();
  final _editFocus = FocusNode();
  String? _requestingEdit;
  QueuedMessage? _editing;
  String? _savingEdit;

  /// Why the text still in the editor was not sent. Changing it, sending it or
  /// leaving the draft clears the message.
  ({bool editing, String text, String message})? _composerError;

  void _blockComposer(String message) {
    final editing = _editing != null;
    _composerError = (editing: editing, text: (editing ? _editInput : _input).text, message: message);
  }

  void _composerChanged() {
    final error = _composerError;
    if (error == null || !mounted) return;
    if ((error.editing ? _editInput : _input).text != error.text) setState(() => _composerError = null);
  }

  void _clearEdit() {
    _composerError = null;
    _requestingEdit = null;
    _editing = null;
    _savingEdit = null;
  }

  void _cancelEdit() {
    final item = _editing;
    if (item == null || _savingEdit != null) return;
    _changeQueue(_queue, QueueChange(_queue.revision, QueueAction.cancelEdit, id: item.id));
    setState(_clearEdit);
  }

  void _saveEdit() {
    final item = _editing;
    final text = _editInput.text.trim();
    if (item == null || _savingEdit != null || !_synced || (text.isEmpty && item.attachments.isEmpty)) return;
    if (text == item.text) return _cancelEdit();
    setState(() {
      _composerError = null;
      _savingEdit = text;
    });
    _changeQueue(_queue, QueueChange(_queue.revision, QueueAction.edit, id: item.id, text: text));
  }

  void _changeQueue(QueueChanged snapshot, QueueChange change) {
    if (!mounted) return;
    if (!_synced || !identical(snapshot, _queue)) {
      TRToast.show(context, message: context.l10n.chatQueueChanged, variant: TRStatusVariant.danger);
      return;
    }
    if (change.action == QueueAction.beginEdit) {
      if (_requestingEdit != null || _editing != null) return;
      setState(() => _requestingEdit = change.id);
    }
    _write((conn) => conn.queueChange(change));
  }

  bool get _synced => mounted && _link == _Link.online && !_meter.opening && !_loading && !_openFailed;

  // A transport failure is not a rejection. Never replay the write. Check
  // the next user turn, not just the last text (a prompt can be repeated).
  void _reconcileSend(List<TranscriptItem> items, int turnStart) {
    final pending = _sending;
    if (pending == null) return;
    if (pending.draft != _current) {
      // A same-socket route switch passed the send without an error.
      _finishSend();
      return;
    }
    final offset = pending.turn - turnStart;
    final user = offset < 0 ? null : items.whereType<UserItem>().skip(offset).firstOrNull;
    final files = pending.item.files;
    _finishSend(
      accepted:
          user != null &&
          user.text == pending.item.text &&
          user.attachments.length == files.length &&
          files.indexed.every((entry) => user.attachments[entry.$1].id == entry.$2.id),
    );
  }

  void _interrupted() {
    _clearEdit();
    if (_adding != null && _adding!.draft == _current && _open != null) {
      _checkingAdd = true;
    } else {
      _finishAdd(accepted: false);
    }
    // Without a known conversation there is no snapshot to reconcile.
    if (_open == null || _sending?.draft != _current) _finishSend(accepted: false);
  }

  void _bindDraft(String? id, {bool initial = false}) {
    _composerError = null;
    if (!initial) {
      _current.flush();
      _draft.removeListener(_draftChanged);
    }
    _current = _store.get(id, widget.projectId);
    _draft.addListener(_draftChanged);
    if (_input.value != _current.value) _input.value = _current.value;
    _lastSlash = _input.text.startsWith('/');
  }

  void _finishSend({bool accepted = true, bool update = true}) {
    final pending = _sending;
    if (pending == null) return;
    _sending = null;
    final departed = _departedSend;
    _departedSend = null;
    if (accepted &&
        departed != null &&
        identical(widget.session.config, _cacheSession) &&
        !widget.session.conversationRemoved(departed.id)) {
      if (_open == departed.id) {
        _pages = departed.pages;
      } else {
        _recent.rememberPage(departed.id, departed.pages);
      }
    }
    pending.draft.finish(accepted: accepted);
    if (!accepted && update && pending.draft == _current) {
      _input.value = _current.value;
      _items.remove(pending.item);
      if (_pages?.last == pending.turn) _pages = null;
    }
  }

  void _draftChanged() {
    if (mounted) setState(() {});
  }

  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  final _setup = ChatSetupController();
  VoidCallback? _unbindChat;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    _unbindChat?.call();
    _unbindChat = HomeShell.bindChat(context, () {
      if (!mounted ||
          route?.isCurrent != true ||
          _inputFocus.context == null ||
          _approvalNeeded.value ||
          _setup.isOpen) {
        return null;
      }
      return (
        focus: _inputFocus.requestFocus,
        attach: widget.session.isDemo ? null : _draft.pickFiles,
        model: !_queueing && !_loading && _setup.ready ? _setup.open : null,
        stop: _running && _synced && !_stopping && !_commands.isOpen ? _stop : null,
      );
    });
  }

  final _composerKey = GlobalKey();

  bool _loading = false;

  Timer? _openDeadline, _slowOpen, _retryOpen, _checkResult, _stalled;
  bool _syncing = false, _openFailed = false;
  int _failures = 0;
  final _elapsed = Stopwatch();

  // Never expose conversation identifiers, server error text or message contents.
  void _trace(String event) {
    if (widget.session.developer) {
      debugPrint('Chat connection: $event (openMs=${_elapsed.elapsedMilliseconds}, failures=$_failures)');
    }
  }

  void _cancelChecks() {
    _openDeadline?.cancel();
    _slowOpen?.cancel();
    _retryOpen?.cancel();
    _checkResult?.cancel();
    _stalled?.cancel();
    _elapsed.stop();
    _syncing = false;
  }

  // An initial open can show a cached preview. Never leave that preview
  // visible on rejection, or discard a confirmed transcript on reconnect.
  void _discardUnconfirmedPreview() {
    if (_loading || _restoring != null) {
      _pages = null;
      _restoring = null;
      _items.clear();
      _index.reset(_items);
      _origin = null;
      _snapshotStart = null;
      _itemStart = _turnStart = 0;
      _following.value = true;
      _scroll.restoreOffset = null;
    }
  }

  void _failedOpen(String reason) {
    _cancelChecks();
    _meter.cancelOpen();
    _failures++;
    _trace(reason);
    setState(() {
      _discardUnconfirmedPreview();
      _openFailed = true;
      _loading = false;
    });
    // The server may reject a deleted conversation indefinitely. Bound automatic
    // retries; never enable writes against a failed or unknown subscription.
    if (_failures <= 3) {
      _retryOpen = Timer(Duration(seconds: 1 << (_failures - 1)), _monitor.start);
    }
  }

  void _retryNow() {
    _failures = 0;
    _monitor.start();
  }

  void _watchResult() {
    if (!_synced || !_running || _open == null) return;
    final activity = widget.session.activity[_open];
    if (activity == null ||
        activity.state != 'idle' ||
        activity.resultSeq <= _resultSeq ||
        _checkResult?.isActive == true) {
      return;
    }
    // The independent activity socket can win the race with TurnDone.
    _checkResult = Timer(const Duration(seconds: 2), () {
      final latest = widget.session.activity[_open];
      if (_synced && _running && latest != null && latest.state == 'idle' && latest.resultSeq > _resultSeq) {
        _trace('missing completion');
        _monitor.start();
      }
    });
  }

  // Pongs and unrelated control frames are not evidence of turn progress.
  // Only probe a silent text stream once until it makes progress again.
  void _watchStream() {
    _stalled?.cancel();
    _stalled = Timer(const Duration(seconds: 35), () {
      if (!_synced ||
          !_running ||
          (!_stopping && _approvalNeeded.value) ||
          _editing != null ||
          _requestingEdit != null) {
        return;
      }
      _trace('silent stream');
      _monitor.start();
    });
  }

  late final ConnectionMonitor _monitor = ConnectionMonitor(
    idle: const Duration(seconds: 10),
    reconnect: _connect,
    ping: () => _conn?.ping(),
    changed: () {
      if (!mounted) return;
      setState(
        () => _link = _monitor.online
            ? _Link.online
            : _monitor.offline
            ? _Link.offline
            : _Link.connecting,
      );
    },
  );

  /// The conversation the socket follows. Differs from the route right after
  /// the first message of a new chat, until the router catches up.
  String? _open;

  // For legacy/demo transcripts without a sequence use the last known
  // committed sequence at the time of the request, never at receipt.
  int _requestedSeq = 0;
  int _resultSeq = 0;

  void _refreshResult() {
    if (_synced && !_running && _editing == null && _requestingEdit == null) {
      setState(() => _openChat(reconnect: true));
    }
  }

  /// Last committed route; a new chat follows the default profile until sent.
  ModelSelection? _savedModel;

  /// Explicit agent or model selection awaiting the next user message.
  ModelSelection? _pendingModel;
  AgentProfiles? _profiles;

  ModelSelection? get _currentModel {
    final selection = _pendingModel ?? _savedModel;
    if (selection != null || _open != null) return selection;
    final id = _profiles?.defaultId;
    return id == null ? null : ModelSelection.agent(id);
  }

  late final _chatSettingsRevision = widget.session.queries.chatSettingsRevision;
  SendMode _sendMode = SendMode.steer;
  bool get _steerByDefault => _running && !_queue.paused && _sendMode == SendMode.steer;

  Future<void> _loadChatSettings() async {
    final revision = _chatSettingsRevision.value;
    try {
      final data = await widget.session.queries.fetch(Queries.chatSettings);
      if (!mounted || revision != _chatSettingsRevision.value) return;
      if (_sendMode != data.defaultSendMode) setState(() => _sendMode = data.defaultSendMode);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.unauthorized) await widget.session.unauthorized();
      // Older servers only support the original follow-up default.
      if (mounted && e.status == 404) setState(() => _sendMode = SendMode.followUp);
    }
  }

  late final _agentRevision = widget.session.queries.agentRevision;

  void _onAgentsChanged() {
    final data = widget.session.queries.currentAgents;
    if (data == null) {
      unawaited(_loadProfiles());
      return;
    }
    _applyProfiles(data);
  }

  void _applyProfiles(AgentProfiles data) {
    setState(() {
      _profiles = data;
      final pendingId = _pendingModel?.agentId;
      if (pendingId != null && !data.agents.any((a) => a.id == pendingId)) {
        _pendingModel = null;
      }
      _meter.invalidatePreview(clear: !_running);
      _refreshPending = true;
      if (!_running && !_meter.opening) _previewUsage();
    });
  }

  Future<void> _loadProfiles() async {
    final revision = _agentRevision.value;
    try {
      final data = await widget.session.queries.fetch(Queries.agents);
      if (!mounted || revision != _agentRevision.value) return;
      _applyProfiles(data);
    } on ApiException catch (e) {
      // Older servers have no profile catalog. Keep model selection available.
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    }
  }

  bool _noProviders = false, _noDefault = false;
  Set<String> _providerIds = const {};

  /// Nothing can answer yet: the chat offers model setup instead of the
  /// composer. Without a default, a model pinned here or by the agent works.
  bool get _needsModel {
    if (_noProviders || !_noDefault) return _noProviders;
    final current = _currentModel;
    bool usable(ModelSelection? s) => s?.provider != null && _providerIds.contains(s!.provider);
    if (current?.provider != null) return !usable(current);
    final agents = _profiles?.agents ?? const <AgentProfile>[];
    final agent =
        agents.where((a) => a.id == current?.agentId).firstOrNull ??
        agents.where((a) => a.id == _profiles?.defaultId).firstOrNull;
    return !usable(agent?.model);
  }

  Widget _modelPrompt() => Column(
    mainAxisSize: MainAxisSize.min,
    spacing: TRLayoutGap.group,
    children: [
      TRText(
        _noProviders ? context.l10n.setupChatHint : context.l10n.chatDefaultHint,
        align: TRTextAlign.center,
      ),
      TRButton(
        intent: AppAction.commit,
        onPressed: () => context.go(Routes.settingsCategory(SettingsCategory.model)),
        child: Text(_noProviders ? context.l10n.setupModel : context.l10n.modelChoose),
      ),
    ],
  );

  // Settings no longer remounts the chat when a provider changes.
  late final _providerRevision = widget.session.queries.providerRevision;

  final _meter = ChatContextState();
  bool _refreshPending = false;

  void _onProvidersChanged() {
    setState(() {
      _refreshPending = true;
      _meter.invalidatePreview(clear: !_running);
    });
    _checkProviders();
  }

  Future<void> _checkProviders() async {
    final revision = _providerRevision.value;
    try {
      final data = await widget.session.queries.fetch(Queries.providers);
      if (!mounted || revision != _providerRevision.value) return;
      setState(() {
        _noProviders = data.providers.isEmpty;
        _noDefault = data.defaultModel == null;
        _providerIds = {for (final p in data.providers) p.id};
        if (_pendingModel?.provider != null && !data.providers.any((p) => p.id == _pendingModel!.provider)) {
          final id = _pendingModel!.agentId;
          _pendingModel = id == null ? null : ModelSelection.agent(id);
          _refreshPending = true;
        }
        if (_refreshPending && !_running && !_meter.opening) _previewUsage();
      });
    } on ApiException catch (e) {
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    }
  }

  void _previewUsage() {
    if (_needsModel || _link != _Link.online) return;
    _refreshPending = false;
    _conn?.usage(requestId: _meter.preview(), selection: _pendingModel);
  }

  void _openChat({bool reconnect = false}) {
    _cancelChecks();
    if (!reconnect) _failures = 0;
    _openFailed = false;
    _olderRequest = null;
    _requestedSeq = widget.session.activity[_open]?.resultSeq ?? 0;
    final requestId = _meter.open(_open, reconnect: reconnect);
    if (_link != _Link.online) return;
    _refreshPending = false;
    _elapsed
      ..reset()
      ..start();
    _slowOpen = Timer(const Duration(seconds: 2), () => setState(() => _syncing = true));
    _openDeadline = Timer(const Duration(seconds: 12), () => _failedOpen('open timeout'));
    _write(
      (conn) => conn.open(
        _open,
        requestId: requestId,
        project: _open == null ? widget.projectId : null,
        selection: _pendingModel,
      ),
    );
  }

  final _commands = TRInlineSuggestionsController<ChatCommand>();
  bool _lastSlash = false;

  KeyEventResult _commandKey(FocusNode node, KeyEvent event) {
    if (_editing != null) {
      if (_editInput.value.composing.isValid || event is! KeyDownEvent) return KeyEventResult.ignored;
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _cancelEdit();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_input.value.composing.isValid) return KeyEventResult.ignored;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.tab &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        !HardwareKeyboard.instance.isMetaPressed) {
      final item = _commands.highlightedItem;
      if (item == null) return KeyEventResult.ignored;
      _pickSuggestion('${item.label} ');
      return KeyEventResult.handled;
    }
    return _commands.handleKeyEvent(event);
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_updateJump);
    _following.addListener(_updateJump);
    _cacheSession = widget.session.config;
    _chatSettingsRevision.addListener(_loadChatSettings);
    _loadChatSettings();
    _agentRevision.addListener(_onAgentsChanged);
    _providerRevision.addListener(_onProvidersChanged);
    _checkProviders();
    _profiles = widget.session.queries.currentAgents;
    _loadProfiles();
    _bindDraft(widget.conversationId, initial: true);
    _input.addListener(_composerChanged);
    _editInput.addListener(_composerChanged);
    _input.addListener(() {
      _current.edit(_input.value);
      if (_rejected != null) setState(() {});
      if (_input.text.startsWith('/') || _lastSlash) {
        setState(() {
          _lastSlash = _input.text.startsWith('/');
        });
      }
    });

    _open = widget.conversationId;
    unawaited(_resolveSummary(_open));
    _loading = _open != null;
    widget.session.activity.addListener(_watchResult);
    widget.session.activity.networkChange.addListener(_monitor.start);
    _monitor.start();
  }

  @override
  void didUpdateWidget(ChatPage old) {
    super.didUpdateWidget(old);
    final id = widget.conversationId;
    if (id == null && _open == null && widget.projectId != old.projectId) {
      unawaited(_resolveSummary(null));
      _pendingModel = null;
      _savedModel = null;
      _bindDraft(null);
      _openChat();
      return;
    }
    if (id != _open) {
      _pendingModel = null;
      _savedModel = null;
      if (TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)) {
        if (id != null) {
          _inputFocus.unfocus();
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _open == null) _inputFocus.requestFocus();
          });
        }
      }
      _switchTo(id);
    } else if (old.searchIndex != widget.searchIndex) {
      _restoring = null;
      if (_match != null) _following.value = true;
      _olderFailed = false;
      _seekMatch();
    }
  }

  @override
  void dispose() {
    unawaited(_browserChanges.close());
    _chatSettingsRevision.removeListener(_loadChatSettings);
    _agentRevision.removeListener(_onAgentsChanged);
    _providerRevision.removeListener(_onProvidersChanged);
    _draft.removeListener(_draftChanged);
    _finishAdd(accepted: false, update: false);
    _finishSend(accepted: false, update: false);
    _current.flush();
    _cancelChecks();
    widget.session.activity.removeListener(_watchResult);
    widget.session.activity.networkChange.removeListener(_monitor.start);
    _monitor.dispose();
    _sub?.cancel();
    _conn?.close();
    _commands.dispose();
    _editInput.dispose();
    _editFocus.dispose();
    _input.dispose();
    _unbindChat?.call();
    _inputFocus.dispose();
    _frameBuffer.dispose();
    _scroll.dispose();
    _following.dispose();
    _showJump.dispose();
    _approvalNeeded.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    _cancelChecks();
    _frameBuffer.flush();
    _trace('connect');
    _interrupted();
    unawaited(_sub?.cancel());
    unawaited(_conn?.close());
    _conn = null;
    // A retry can fire after changeServer clears the session but before disposal.
    final config = widget.session.config;
    if (config == null) return;
    late final ChatConnection conn;
    conn = ChatConnection(
      config,
      onReceive: () {
        if (identical(conn, _conn)) _monitor.received();
      },
    );
    _conn = conn;
    _sub = conn.events.listen((event) {
      if (mounted && identical(conn, _conn)) _onEvent(event);
    });
    try {
      await conn.connect();
      if (!mounted || !identical(conn, _conn)) return;
      _monitor.connected();
      _openChat(reconnect: true);
    } catch (_) {
      if (identical(conn, _conn)) _monitor.lost();
    }
  }

  Object _viewport = Object();
  final _recent = _RecentTranscripts();
  late final CoreConfig? _cacheSession;

  void _rememberTranscript() {
    final id = _open;
    if (id == null || widget.session.conversationRemoved(id)) return;
    if (_sending?.draft == _current) {
      if (_pages case final pages?) _departedSend = (id: id, pages: pages);
      return;
    }
    _recent.rememberPage(id, _pages);
    final mark = _readingPosition();
    _recent.rememberPosition(id, mark);
    if (_restoring != null || (mark != null && mark.offset < 0 && _snapshotStart != null)) return;
    // Keep only the socket page, not arbitrarily many prepended pages. The
    // centered viewport already measures offsets relative to this page.
    final split = _snapshotStart == null ? 0 : _items.indexOf(_snapshotStart!);
    if (split < 0 || _items.length - split > _RecentTranscripts.maxRows) return;
    final pixels = _match == null && !_following.value && _scroll.positions.length == 1
        ? _scroll.offset
        : null;
    _recent.remember(
      id,
      split == 0 ? _items : _items.sublist(split),
      _itemStart + _items.take(split).storedCount,
      _turnStart + _items.take(split).whereType<_UserItem>().length,
      _running,
      _origin,
      pixels != null && pixels.isFinite ? pixels : null,
    );
  }

  /// Follows [id] on the socket. Focus is left alone: re-requesting it while
  /// the user is already typing restarts the text input connection on the web
  /// and drops the keystroke in flight.
  void _switchTo(String? id) {
    _frameBuffer.flush();
    final sameSession = _cacheSession != null && identical(widget.session.config, _cacheSession);
    final target = sameSession && id != null && !widget.session.conversationRemoved(id) ? id : null;
    final preview = target == null ? null : _recent.take(target);
    final position = target == null ? null : _recent.takePosition(target);
    final page = target == null ? null : _recent.takePage(target);
    if (sameSession) _rememberTranscript();
    // Leaving before recovery means the pending turn cannot be checked.
    if (!_synced && _sending?.draft == _current) _finishSend(accepted: false);
    if (_checkingAdd) _finishAdd(accepted: false);
    _clearEdit();
    _queue = const QueueChanged(0, false, []);
    _goal = null;
    _goalRequest = 0;
    _bindDraft(id);
    _open = id;
    unawaited(_resolveSummary(id));
    _resultSeq = 0;
    setState(() {
      _viewport = Object();
      _restoring = preview == null && widget.searchIndex == null ? position : null;
      _pages = page;
      _rejected = null;
      _match = null;
      _seeking = false;
      _items.clear();
      if (preview != null) _items.addAll(preview.items);
      _index.reset(_items);
      _itemStart = preview?.itemStart ?? 0;
      _turnStart = preview?.turnStart ?? 0;
      _snapshotStart = null;
      _origin = preview?.origin;
      _olderFailed = false;
      _approvalNeeded.value = false;
      _activity = null;
      _running = preview?.running ?? false;
      // A preview is not an acknowledgement: sends, paging, model selection
      // and unread receipts still wait for the matching Opened frame.
      _loading = id != null;
      _scroll.restoreOffset = preview?.offset;
      _following.value = preview?.offset == null;
    });
    _openChat();
  }

  Future<void> _resolveSummary(String? id) async {
    final session = widget.session;
    try {
      final missing = id != null && session.conversations?.any((c) => c.id == id) != true;
      if (!missing && !session.hasMoreProjects) return;
      if (missing && !await session.ensureConversation(id)) return;
      if (!mounted || _open != id || session != widget.session) return;
      final pid = id == null
          ? widget.projectId
          : session.conversations?.where((c) => c.id == id).firstOrNull?.project;
      if (session.hasMoreProjects && pid != null) await session.ensureProject(pid);
      if (mounted && _open == id && session == widget.session) setState(() {});
    } on ApiException catch (e) {
      // The chat socket can still open the transcript without sidebar metadata.
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    }
  }

  /// The project of the open conversation, or of the new chat.
  Project? get _project {
    final id = _open;
    final pid = id == null
        ? widget.projectId
        : widget.session.conversations?.where((c) => c.id == id).firstOrNull?.project;
    return widget.session.project(pid);
  }

  Future<void> _loadOlder() async {
    final id = _open;
    final before = _itemStart;
    if (id == null || before == 0 || _olderRequest != null || _meter.opening || !_monitor.online) return;
    final request = _PageRead();
    setState(() {
      _olderFailed = false;
      _olderRequest = request;
    });
    bool current() => mounted && _olderRequest == request && _open == id && _monitor.online;
    try {
      final page = await api.transcriptPage(id, before: before);
      if (!current()) return;
      // An overlapping page would duplicate turns and change branch targets.
      if (page.items.isEmpty ||
          page.itemStart < 0 ||
          page.itemStart + page.items.length != before ||
          page.turnStart < 0 ||
          page.turnStart + page.items.whereType<UserItem>().length != _turnStart) {
        throw const FormatException('Invalid transcript page');
      }
      final older = page.items.map(_fromTranscript).toList();
      for (final (i, row) in older.indexed) {
        request.reconcile(row);
        // Reuse live forms (including their in-flight response guard) when
        // their authoritative position first enters the loaded interval.
        if (row is _RequestItem && row.state is RequestPending) {
          older[i] = _index.detached[row.id] ?? row;
        }
        _index.add(older[i]);
      }
      _approvalNeeded.value = _pendingRequests.isNotEmpty;
      if (_items.whereType<_UserItem>().isEmpty) _savedModel ??= ModelSelection.restore(page.items);
      _snapshotStart ??= _items.firstOrNull;
      _items.insertAll(0, older);
      _itemStart = page.itemStart;
      _turnStart = page.turnStart;
      if (_seeking) _seekMatch();
    } on ApiException catch (e) {
      if (current() && e.unauthorized) await widget.session.unauthorized();
      if (current()) _olderFailed = true;
    } on FormatException {
      if (current()) _olderFailed = true;
    } finally {
      if (mounted && _olderRequest == request) {
        setState(() {
          _olderRequest = null;
          if (_open == id && _monitor.online) _restoreReading();
        });
      }
    }
  }

  _AssistantItem? _pendingOwner;
  late final _frameBuffer = ReplyFrameBuffer((text) {
    _pendingOwner!.text += text;
    _pendingOwner = null;
  });

  _ReadingPosition? _restoring;

  _ReadingPosition? _readingPosition() {
    if (_restoring != null) return _restoring;
    if (_following.value || _match != null || _scroll.positions.length != 1) return null;
    final offset = _scroll.offset;
    if (!offset.isFinite || _items.isEmpty) return null;
    final anchor = _layoutStart ?? _items.first;
    if (!anchor.stored) return null;
    final index = _items.indexOf(anchor);
    if (index < 0) return null;
    final absolute = _itemStart + _items.take(index).storedCount;
    return _ReadingPosition(
      absolute,
      _turnStart + _items.take(index).whereType<_UserItem>().length,
      offset < 0 ? _itemStart : absolute,
      offset,
      _ReadingPosition.identify(anchor),
    );
  }

  // Resolve the bookmark against authoritative rows, not a cached preview.
  // Never lay out a negative offset against a truncated history: Flutter
  // clamps it before the first older page can arrive.
  void _restoreReading() {
    final mark = _restoring;
    if (mark == null) return;
    if (!_olderFailed && mark.first < _itemStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(mark, _restoring) && _synced) unawaited(_loadOlder());
      });
      return;
    }
    _restoring = null;
    if (!_olderFailed && mark.matches(_items, _itemStart, _turnStart)) {
      // A local chat uses a non-centered viewport (null center). Changing
      // that to a centered sliver at row zero replaces its ScrollPosition.
      _origin = mark.index == 0 ? null : mark.index - _itemStart;
      _snapshotStart = null;
      _following.value = false;
      // An already mounted preview has the reader's current position. Do
      // not leave a one-shot offset for an unrelated future scrollable.
      _scroll.restoreOffset = _scroll.hasClients ? null : mark.offset;
    } else {
      _origin = _tailOrigin();
      _snapshotStart = null;
      _following.value = true;
      _scroll.restoreOffset = null;
    }
  }

  void _onEvent(CoreEvent e) {
    if (e is CoreError && e.message == ChatConnection.disconnected) {
      _cancelChecks();
      _trace('lost');
      _frameBuffer.flush();
      _interrupted();
      _monitor.lost();
      return;
    }
    if (_link != _Link.online) return;
    if (_openFailed) return;
    if (_meter.opening && e is CoreError) {
      _failedOpen('open rejected');
      return;
    }
    // Ignore queued transcript frames before batching text, but always settle
    // an outstanding send against its original draft.
    if (_meter.opening &&
        e is! Opened &&
        e is! CoreError &&
        e is! QueueAck &&
        !(_sending != null && _sending!.draft != _current && (e is Created || e is TurnActivity))) {
      return;
    }
    if (e is AssistantDelta || e is AssistantStart) {
      _watchStream();
    } else if (e is TurnDone ||
        e is ToolCallEvent ||
        e is RequestEvent ||
        e is TurnActivity && e.phase != TurnPhase.responding && e.phase != TurnPhase.generating) {
      _stalled?.cancel();
    }
    final last = _items.lastOrNull;
    if (e is AssistantDelta && last is _AssistantItem && last.visible) {
      if (e.text.isEmpty) return;
      _pendingOwner = last;
      _frameBuffer.add(e.text, length: last.text.length, reading: !_following.value);
      return;
    }
    if (e is TurnActivity && _running && _activity?.phase == e.phase && _activity?.tool == e.tool) {
      _activity = e;
      return;
    }
    if (e is SummaryDelta && last is _SummaryItem && last.id == e.id) {
      last.text += e.text;
      return;
    }
    _frameBuffer.flush();
    if (e is Opened) {
      if (!_meter.opened(e)) return;
      _cancelChecks();
      _trace('snapshot');
      _failures = 0;
    } else if (e is ContextUsage) {
      if (!_meter.update(e)) return;
    }
    final previousLength = _items.length;
    setState(() {
      switch (e) {
        case QueueAck(:final id, :final message):
          if (_adding?.message.id != id) return;
          final current = _adding!.draft == _current;
          _finishAdd(accepted: message == null);
          if (current && message != null) {
            _blockComposer(context.l10n.serverError(message));
          }
        case QueueEditing(:final id):
          if (_requestingEdit != id) return;
          _requestingEdit = null;
          final item = _queue.pending.where((m) => m.id == id).firstOrNull;
          if (item == null) {
            _changeQueue(_queue, QueueChange(_queue.revision, QueueAction.cancelEdit, id: id));
            return;
          }
          _editing = item;
          _editInput.value = TextEditingValue(
            text: item.text,
            selection: TextSelection.collapsed(offset: item.text.length),
          );
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _editing?.id == id) _editFocus.requestFocus();
          });
        case QueueError(:final message):
          final saving = _savingEdit != null;
          _requestingEdit = null;
          _savingEdit = null;
          if (saving && _editing != null) {
            _blockComposer(context.l10n.serverError(message));
          } else {
            TRToast.show(
              context,
              message: context.l10n.serverError(message),
              variant: TRStatusVariant.danger,
            );
          }
        case GoalChanged(:final goal):
          _goal = goal;
          if (goal == null) _goalRequest = 0;
        case QueueChanged():
          _queue = e;
          if (_editing case final editing?) {
            final updated = e.pending.where((m) => m.id == editing.id).firstOrNull;
            if (updated == null || updated.text == _savingEdit) {
              _clearEdit();
            }
          }
          final accepted = e.pending.any((item) => item.id == _adding?.message.id);
          if (accepted || _checkingAdd) _finishAdd(accepted: accepted);
        case QueueApplied(:final id, :final item):
          if (id == _adding?.message.id) _finishAdd(accepted: true);
          _startPage(_nextTurn);
          if (_following.value) _scroll.moveToTail(sent: true);
          _items.add(_fromTranscript(item));
          _running = true;
          _meter.invalidatePreview();
          _savedModel = ModelSelection.restore([item]) ?? _savedModel;
          _pendingModel = null;
        case Opened(:final items, :final running):
          _goal = e.goal;
          if (_goal == null) _goalRequest = 0;
          _checkApplied(e);
          // A refresh of the current turn must not drop its reserved space or
          // rebase the scroll coordinates. Never inherit it on a later turn.
          final samePage =
              _items.isNotEmpty &&
              _turnStart == e.turnStart &&
              _itemStart == e.itemStart &&
              _snapshotStart == null;
          _rejected = null;
          _stopping = false;
          _reconcileSend(items, e.turnStart);
          final forms = {
            for (final r in _index.requests.values)
              if (r.state is RequestPending) r.id: r.formVersion + (r.responding ? 1 : 0),
          };
          _olderRequest = null;
          _olderFailed = false;
          if (widget.searchIndex == null && !_following.value) {
            _restoring ??= _readingPosition();
          }
          _itemStart = e.itemStart;
          _turnStart = e.turnStart;
          _snapshotStart = null;
          _savedModel = ModelSelection.restore(items, latestRoute: e.latestRoute);
          if (running) _pendingModel = null;
          _items
            ..clear()
            ..addAll(items.map(_fromTranscript));
          _index.reset(_items, e);
          // Lay out the newest turn first. Keep the same origin while reading
          // a cached page, even if its refresh appends another turn.
          if (_pages != null && _pages?.last != _nextTurn - 1) _pages = null;
          final keepOrigin = _pages != null && samePage && (_origin == null || _origin! < _items.length);
          if (!keepOrigin && (_following.value || _origin == null || _origin! >= _items.length)) {
            _origin = _tailOrigin();
          }
          // A still-pending form may be submitted manually again; never
          // retain the old form's submitted flag or replay its values.
          if (forms.isNotEmpty) {
            for (final r in _index.requests.values) {
              r.formVersion = forms[r.id] ?? 0;
            }
          }
          if (!running && (e.revision == null || _refreshPending)) _previewUsage();
          _resultSeq = e.resultSeq ?? _requestedSeq;
          _running = running;
          _activity = e.activity;
          _loading = false;
          _restoreReading();
          _watchResult();
          _seekMatch();
        case ContextChanged():
          _refreshPending = true;
          if (!_running) _previewUsage();
        case ContextUsage():
          break;
        case Compacted(:final checkpoint):
          _items.add(_SummaryItem.compacted(checkpoint));
        case CommandResult(:final text):
          _finishSend(accepted: false);
          _stopping = false;
          if (_activity == null) _running = false;
          _items.add(_CommandItem(text));
        case Created(:final conversation):
          final origin = _sending?.draft;
          if (origin == null) return;
          _store.created(origin, conversation.id);
          widget.session.addConversation(conversation);
          if (origin != _current) {
            final turn = _sending!.turn;
            _departedSend = (id: conversation.id, pages: (first: turn, last: turn));
            return;
          }
          // The server has applied the new-chat default. Keep that route even
          // after the conversation acquires an id and settings change.
          _savedModel = _currentModel;
          _open = conversation.id;
          _meter.created(conversation.id);
          // Give the new chat its address without rebuilding the page.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && widget.conversationId == null && _open == conversation.id) {
              HomeShell.openConversation(context, conversation.id);
            }
          });
        case TurnActivity():
          final otherDraft = _sending != null && _sending!.draft != _current;
          _finishSend();
          if (otherDraft) return;
          _meter.invalidatePreview();
          if (!_running || _activity == null) {
            _savedModel = _pendingModel ?? _savedModel;
            _pendingModel = null;
          }
          _activity = e;
          _running = true;
        case ThoughtEvent(:final seconds):
          _items.add(_ThoughtItem(seconds));
        case SummaryDelta(:final id, :final text):
          final last = _items.lastOrNull;
          if (last is _SummaryItem && last.id == id) {
            last.text += text;
          } else {
            _items.add(_SummaryItem(id, text));
          }
        case AssistantStart():
          _finishSend();
          _items.add(_AssistantItem('', fresh: true));
        case AssistantDelta(:final text):
          final last = _items.lastOrNull;
          if (last is _AssistantItem) {
            last.text += text;
          } else {
            _items.add(_AssistantItem(text, fresh: true));
          }
        case SubagentEvent(:final run):
          if (e.insert && !_index.runs.containsKey(run.id)) {
            final row = _RunItem(run);
            _items.add(row);
            _index.add(row);
          } else {
            if (!_index.runs.containsKey(run.id)) _olderRequest?.runs[run.id] = run;
            _index.update(run);
          }
        case ToolCallEvent(:final id, :final name, :final arguments, :final startedAt):
          final row = _ToolItem(id, name, arguments, startedAt: startedAt ?? DateTime.now());
          _items.add(row);
          _index.add(row);
        case ToolResultEvent(:final id, :final ok, :final output):
          final item = _index.tools[id];
          if (item == null) {
            _olderRequest?.tools[id] = e;
          } else {
            item.finish(ok, output);
            if (item.name.startsWith('browser_')) _browserChanges.add(null);
          }
        case RequestEvent(:final id, :final request):
          final row = _RequestItem(id, request, const RequestPending());
          _items.add(row);
          _index.add(row);
        case AssistantAttachmentEvent(:final file):
          _items.add(_AttachmentItem(file));
        case ImageEvent(:final data, :final ratio):
          _items.add(_ImageItem(data, ratio));
        case RequestUpdated(:final id, :final state):
          final item = _index.requests[id];
          if (item == null || _index.detached.containsKey(id)) {
            _olderRequest?.requests[id] = state;
          }
          if (state is! RequestPending && _index.detached.remove(id) != null) {
            _index.requests.remove(id);
          }
          if (item != null) {
            item.state = state;
            item.responding = false;
          }
        case TurnDone(:final stopped):
          _stopping = false;
          _finishSend();
          _resultSeq = e.resultSeq ?? _resultSeq;
          _activity = null;
          _running = false;
          _items.removeWhere((i) => i is _AssistantItem && !i.visible);
          if (_refreshPending || _meter.usage == null) _previewUsage();
          if (stopped) _items.add(_NoticeItem(context.l10n.chatStopped));
          final id = _open;
          if (id != null) widget.session.touchConversation(id);
        case CoreError(:final message):
          if (_checkingAdd) _finishAdd(accepted: false);
          _stopping = false;
          for (final r in _index.requests.values) {
            if (r.responding) {
              r.responding = false;
              r.formVersion++;
            }
          }
          final otherDraft = _sending != null && _sending!.draft != _current;
          final pending = _sending;
          _finishSend(accepted: false);
          if (otherDraft) return;
          _discardUnconfirmedPreview();
          if (_activity == null) {
            _running = false;
            if (!_meter.opening && _refreshPending) _previewUsage();
          }
          if (pending != null) {
            _rejected = (item: pending.item, original: pending.original, error: _ErrorItem(message));
          } else {
            _items.add(_ErrorItem(message, turnFailed: _activity != null));
          }
          _loading = false;
      }
      if (e is! Opened && (_items.length > previousLength || e is RequestUpdated || e is TurnDone)) {
        _trimTail();
      }
      if (e is Opened || e is RequestEvent || e is RequestUpdated) {
        _approvalNeeded.value = _pendingRequests.isNotEmpty;
      }
    });
  }

  void _chooseModel(ModelSelection result) {
    setState(() {
      _pendingModel = result;
      _meter.invalidatePreview(clear: true);
      _previewUsage();
    });
  }

  bool _confirmingGoal = false;

  Future<void> _confirmGoalReplacement(String text, String objective, Goal goal) async {
    final draft = _current;
    // The composer clears before onSend. Keep the command until confirmed.
    _input.text = text;
    _confirmingGoal = true;
    final confirmed = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.goalReplaceTitle),
        description: Text(context.l10n.goalReplaceWarning),
        content: Text(context.l10n.goalReplaceDetails(goal.objective, objective)),
        actions: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: AppAction.commit,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.goalReplace),
          ),
        ],
      ),
    );
    _confirmingGoal = false;
    if (!mounted || draft != _current || text != _input.text) return;
    if (confirmed != true) {
      _pickSuggestion(text);
      return;
    }
    if (!_synced || !identical(goal, _goal)) {
      setState(() => _blockComposer(context.l10n.goalChanged));
      return;
    }
    _send(text, replaceGoal: goal);
  }

  void _send(String text, {bool steer = false, bool fromPanel = false, Goal? replaceGoal}) {
    if (_confirmingGoal) return;
    if (_sending != null || _adding != null || !_synced || _restoring != null) return;
    // Goal controls must reach a running turn rather than become queued text.
    final parsed = parseCommand(text);
    final isGoal = parsed?.command == ChatCommand.goal;
    if (_queueing && !isGoal) {
      if (_open == null || !_draft.ready) return;
      final message = QueuedMessage(
        const Uuid().v4(),
        text,
        attachments: _current.submit(text),
        steer: steer,
      );
      setState(() => _adding = (draft: _current, message: message, turn: _nextTurn));
      _write((conn) => conn.queueAdd(message));
      return;
    }
    if (_open == null && widget.projectId != null && _project == null) return;
    final goalArgs = isGoal ? parsed!.args.trim() : null;
    if (goalArgs != null) {
      if (goalArgs.isEmpty) {
        setState(() => _goalRequest++);
        return;
      }
      final action = GoalAction.parse(goalArgs);
      if (action == GoalAction.pause || action == GoalAction.clear) {
        _write((conn) => conn.execute(ChatCommand.goal, goalArgs, null));
        return;
      }
      if (_goalBusy) {
        _pickSuggestion(text);
        setState(() => _blockComposer(context.l10n.goalBusy));
        return;
      }
      final goal = _goal;
      if (action == null && goal != null && goal.status != GoalStatus.completed && replaceGoal == null) {
        _confirmGoalReplacement(text, goalArgs, goal);
        return;
      }
      if (replaceGoal != null) _input.clear();
      // Start and resume are persisted user turns, including in a new chat.
      // Their wire command carries no attachments; keep those in the draft.
    } else if (parsed != null || text == '/') {
      final command = parsed?.command ?? (text == '/' ? ChatCommand.help : null);
      final args = parsed?.args ?? '';
      if (command == null || (command != ChatCommand.compact && args.isNotEmpty)) {
        setState(() => _items.add(_CommandItem(context.l10n.chatUnknownCommand)));
        _scroll.moveToTail();
        return;
      }
      setState(() {
        _rejected = null;
        _running = true;
        _following.value = true;
      });
      if (command != ChatCommand.help) _meter.invalidatePreview();
      _write((conn) => conn.execute(command, args, _pendingModel));
      _scroll.moveToTail();
      return;
    }
    final original = text;
    if (goalArgs != null) {
      text = goalArgs == GoalAction.resume.name ? '/goal resume' : goalArgs;
    } else {
      if (text.startsWith('//')) text = text.substring(1);
      if (!_draft.ready) return;
    }
    final files = _current.submit(fromPanel ? '' : original, includeFiles: !isGoal);
    final item = _UserItem(text, files);
    _sending = (draft: _current, item: item, original: original, turn: _nextTurn);
    setState(() {
      _rejected = null;
      _seeking = false;
      _startPage(_sending!.turn);
      _items.add(item);
      _activity = null;
      _running = true;
      _following.value = true;
    });
    _meter.invalidatePreview();
    _watchStream();
    if (goalArgs != null) {
      _write((conn) => conn.execute(ChatCommand.goal, goalArgs, _pendingModel, replaceGoal: replaceGoal));
    } else {
      _write((conn) => conn.send(text, selection: _pendingModel, attachments: files));
    }
    _scroll.moveToTail(sent: true);
  }

  void _write(void Function(ChatConnection) write) {
    try {
      write(_conn!);
    } catch (_) {
      _onEvent(const CoreError(ChatConnection.disconnected));
    }
  }

  void _stop() {
    if (!_synced || !_running || _stopping) return;
    setState(() => _stopping = true);
    _watchStream();
    _write((conn) => conn.stop());
  }

  // Only accept one response until request_updated or a fresh snapshot.
  void _respond(String request, void Function(ChatConnection) write) {
    if (!_synced) return;
    final item = _index.requests[request];
    if (item == null || item.responding || item.state is! RequestPending) return;
    setState(() => item.responding = true);
    _write(write);
  }

  @override
  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) =>
      _respond(request, (conn) => conn.approve(request, scope: scope));
  @override
  void deny(String request) => _respond(request, (conn) => conn.deny(request));
  @override
  void choose(String request, int option) => _respond(request, (conn) => conn.choose(request, option));
  @override
  void answer(String request, List<QuestionAnswer> answers) =>
      _respond(request, (conn) => conn.answer(request, answers));
  @override
  void dismiss(String request) => _respond(request, (conn) => conn.dismiss(request));
  @override
  void connected(String request) {
    _respond(request, (conn) => conn.connected(request));
    widget.session.notifyMcpChanged();
  }

  @override
  void connectionFailed(String request) {
    _respond(request, (conn) => conn.connectionFailed(request));
    widget.session.notifyMcpChanged();
  }

  @override
  CoreApi get api => widget.session.api;
  @override
  void submitForm(String request, Map<String, Object?> values) =>
      _respond(request, (conn) => conn.submitForm(request, values));
  @override
  void linkDone(String request) => _respond(request, (conn) => conn.linkDone(request));
  @override
  void verify(String request, List<int> sealedCode) =>
      _respond(request, (conn) => conn.verify(request, sealedCode));

  @override
  void submitCredential(String request, Map<String, String> fields) =>
      _respond(request, (conn) => conn.submitCredential(request, fields));

  Iterable<_RequestItem> get _pendingRequests =>
      _index.requests.values.where((item) => item.state is RequestPending);
  bool get _secureEntry => _pendingRequests.any(
    (item) => switch (item.request) {
      BrowserHelpRequest() ||
      VerificationRequest() ||
      CredentialRequest() ||
      McpConnectRequest(auth: 'token') => true,
      _ => false,
    },
  );
  bool get _canAttach => _editing == null && !_secureEntry && !_needsModel && !widget.session.isDemo;

  ValueChanged<ChatAttachment>? _viewerAttach(String conversation) =>
      mounted && _open == conversation && _canAttach ? _draft.addReference : null;

  // The jump button only appears away from the tail. A row that exists for it
  // alone must not change the scroll extent. Read after the dock is laid out.
  bool _jumpRow = false;
  double _jumpExtent() =>
      _jumpRow ? TRControlMetrics.heightOf(UnumSize.composer(context)) + QueuePanel.gap : 0;

  /// One row above the editor for everything that used to float over the text.
  Widget _dockControls(bool jump, Widget? panel) => Row(
    spacing: QueuePanel.gap,
    children: [
      if (jump)
        TRIconButton(
          key: const ValueKey('jump-to-latest'),
          uiSize: UnumSize.composer(context),
          intent: AppAction.panel(open: false, warning: false),
          label: context.l10n.chatScrollToLatest,
          icon: const Icon(LucideIcons.arrowDown),
          onPressed: () {
            _following.value = true;
            setState(_trimTail);
            _scroll.moveToTail();
          },
        ),
      Expanded(key: const ValueKey('dock-panels'), child: panel ?? const SizedBox.shrink()),
    ],
  );

  @override
  Widget build(BuildContext context) {
    // Bind callbacks to the owner, not to the mutable socket selection.
    final id = widget.fromSearch ? null : _open;
    return FileWorkspace(
      key: ValueKey((_store, _open, widget.projectId)),
      saved: id == null ? null : _store.panel(id),
      onSave: id == null ? null : (value) => _store.savePanel(id, value),
      restore: (data) => data.containsKey('runs')
          ? _restoreInspector(widget.session, _approvalNeeded, data)
          : restoreFilePanel(widget.session, data, attach: _viewerAttach),
      child: Builder(
        builder: (context) {
          openDemoFile(widget.session, context);
          return _conversation(context);
        },
      ),
    );
  }

  Widget _conversation(BuildContext context) {
    final current = _currentModel;
    // The profile's enabled flag controls its instructions, not availability.
    final profiles = _profiles?.agents ?? const <AgentProfile>[];
    final agent =
        profiles.where((a) => a.id == current?.agentId).firstOrNull ??
        profiles.where((a) => a.id == _profiles?.defaultId).firstOrNull;
    final waiting = (_loading && _items.isEmpty) || (_restoring != null && !_loading);
    final empty = _items.isEmpty && _index.detached.isEmpty && _rejected == null && !_loading && !_running;
    final pendingRequests = _pendingRequests;
    // Desktop can clear the session before the chat route finishes unmounting.
    final browserApi = widget.session.config == null ? null : widget.session.api;
    final browserHelp = pendingRequests.any((item) => item.request is BrowserHelpRequest);
    final secureEntry = _secureEntry;
    final title = widget.session.conversations?.where((c) => c.id == _open).firstOrNull?.title;
    final project = _project;
    final missingProject = _open == null && widget.projectId != null && project == null;
    final queue = _queue;
    final goal = _goal;
    // Background runs can outlive their parent turn and span multiple batches.
    final activeRuns = [
      for (final run in _index.active.values)
        if (run.status == 'waiting_for_approval') run,
      for (final run in _index.active.values)
        if (run.status != 'waiting_for_approval') run,
    ];
    final conversation = _open;
    void stopError(String message) {
      if (mounted && _open == conversation) setState(() => _items.add(_ErrorItem(message)));
    }

    final queueing = _queueing;
    final l = context.l10n;
    String composerHint() {
      if (browserHelp) return l.chatOpenTheBrowserAbove;
      if (secureEntry) return l.chatUseTheSecureFormAbove;
      if (!queueing) return l.chatMessageUnum;
      if (queue.paused) return l.chatQueuePausedHint;
      if (_steerByDefault) return l.chatSteerHint;
      if (pendingRequests.isNotEmpty) return l.chatQueueDuringRequest;
      return l.chatQueueHint;
    }

    final status = _link == _Link.offline
        ? l.chatOfflineReconnecting
        : _link != _Link.online
        ? null
        : _openFailed
        ? l.chatSyncFailed
        : _syncing
        ? l.chatSyncing
        : null;
    final floating = !empty && !_needsModel;
    final ready =
        _sending == null &&
        _adding == null &&
        _synced &&
        _restoring == null &&
        !missingProject &&
        (!queueing || _open != null);
    final canAttach = _canAttach;
    final canSend = ready && _draft.ready;
    final choices = !secureEntry && !queueing && canSend && !_input.value.composing.isValid
        ? suggestions(_input.text)
        : const <ChatCommand>[];
    return WindowPane(
      key: ValueKey(empty),
      keepTitle: true,
      titleSurface: false,
      header: TRPaneHeader.standard(
        leadingAlignment: WindowPane.integrated(context)
            ? TRPaneHeaderLeadingAlignment.box
            : TRPaneHeaderLeadingAlignment.glyph,
        leading: widget.fromSearch
            ? TRPaneLeading.icon(
                label: context.l10n.commonBack,
                icon: LucideIcons.arrowLeft,
                onPressed: () => Navigator.of(context, rootNavigator: true).maybePop(),
              )
            : TRPaneLeading.custom(HomeShell.menuButton),
        trailing: TRPaneTrailing.icons(
          ChatSetup(
            controller: _setup,
            key: ValueKey((_providerRevision.value, _agentRevision.value)),
            session: widget.session,
            agents: profiles,
            agent: agent,
            selection: current,
            enabled: !_noProviders && !queueing && !_loading && !secureEntry,
            onChanged: _chooseModel,
          ),
          !widget.fromSearch && TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)
              ? TRIconButton(
                  appearance: AppAction.auxiliary,
                  label: context.l10n.commonSearch,
                  icon: const Icon(LucideIcons.search),
                  onPressed: () => HomeShell.search(context),
                )
              : null,
        ),
        title: _loading && title == null
            ? const TRPaneTitle.custom(LoadingRegion(child: LoadingLine(.42)))
            : TRPaneTitle.text(title ?? context.l10n.chatNewConversation),
      ),
      body: Builder(
        builder: (context) => Padding(
          padding: empty ? EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)) : EdgeInsets.zero,
          child: ChatFileDrop(
            enabled: canAttach,
            conversation: (_open, widget.projectId),
            onFiles: (files) {
              _inputFocus.requestFocus();
              return _draft.add(files);
            },
            child: _ChatViewport(
              floating: floating,
              jumpExtent: _jumpExtent,
              transcript: (bottomInset) => waiting && _link == _Link.offline
                  ? Center(
                      child: TRButton(onPressed: _monitor.start, child: Text(context.l10n.routerRetry)),
                    )
                  : waiting
                  ? Padding(
                      padding: EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)),
                      child: _DelayedReveal(
                        delay: const Duration(milliseconds: 150),
                        child: TranscriptLoading(bottomInset: bottomInset),
                      ),
                    )
                  : empty
                  ? _needsModel
                        ? Center(child: _modelPrompt())
                        : _EmptyState(project: project)
                  : // Evicting a focused SelectionArea must not restore focus to the composer.
                    NotificationListener<ScrollMetricsNotification>(
                      onNotification: (notification) {
                        if (notification.depth == 0) _updateJump();
                        return false;
                      },
                      child: FocusScope(
                        child: _ConversationTranscript(
                          key: ObjectKey(_match ?? _viewport),
                          match: _match,
                          seeking: _seeking,
                          session: widget.session,
                          items: _rejected == null ? _items : [..._items, _rejected!.item, _rejected!.error],
                          onAttach: canAttach ? _draft.addReference : null,
                          viewerAttach: _viewerAttach,
                          pendingRequests: _index.detached.values.toList(),
                          sending: _sending?.item,
                          rejected: _rejected?.item,
                          userActions: _userActions,
                          bottomInset: bottomInset,
                          itemStart: _itemStart,
                          turnStart: _turnStart,
                          snapshotStart: _match ?? _layoutStart,
                          loadingOlder: _olderRequest != null,
                          olderFailed: _olderFailed,
                          loadOlder: _loadOlder,
                          scroll: _scroll,
                          following: _following,
                          running: _running,
                          online: _synced,
                          pages: _pages,
                          activity: _activity,
                          responder: this,
                          conversation: _open,
                          approval: _approvalNeeded,
                          onStopError: stopError,
                          actions: _actions,
                        ),
                      ),
                    ),
              composer: _needsModel
                  ? empty
                        ? null
                        : _centered(
                            Padding(
                              padding: TRChatComposer.dockInsets(
                                mobile: TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width),
                              ),
                              child: ValueListenableBuilder<bool>(
                                valueListenable: _showJump,
                                builder: (_, jump, _) {
                                  _jumpRow = jump;
                                  return Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: QueuePanel.gap,
                                    children: [if (jump) _dockControls(true, null), _modelPrompt()],
                                  );
                                },
                              ),
                            ),
                          )
                  : _centered(
                      Padding(
                        padding: TRChatComposer.dockInsets(
                          mobile: TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width),
                        ),
                        child: _ComposerFeedback(
                          child: Focus(
                            key: _composerKey,
                            canRequestFocus: false,
                            onKeyEvent: _commandKey,
                            child: BrowserTabsScope(
                              api: browserApi,
                              changes: _browserChanges.stream,
                              id: !secureEntry && _index.browser ? conversation : null,
                              builder: (tabs) => ValueListenableBuilder<bool>(
                                valueListenable: _showJump,
                                builder: (_, jump, _) {
                                  _jumpRow =
                                      jump &&
                                      (_editing != null ||
                                          queue.pending.isEmpty &&
                                              !queue.paused &&
                                              tabs.isEmpty &&
                                              activeRuns.isEmpty &&
                                              goal == null &&
                                              _goalRequest == 0);
                                  return Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: QueuePanel.gap,
                                    children: [
                                      if (status != null && !(waiting && _link == _Link.offline))
                                        Semantics(
                                          liveRegion: true,
                                          child: Row(
                                            children: [
                                              Expanded(child: AppText.secondary(status)),
                                              TRButton(
                                                appearance: AppAction.retry,
                                                onPressed: _retryNow,
                                                child: Text(l.routerRetry),
                                              ),
                                            ],
                                          ),
                                        ),
                                      if (_open == null)
                                        Align(
                                          alignment: AlignmentDirectional.centerStart,
                                          child: _ChatLocation(
                                            session: widget.session,
                                            projectId: widget.projectId,
                                            enabled: !_running,
                                          ),
                                        ),
                                      if (_composerError case final error?
                                          when error.editing == (_editing != null))
                                        InlineError(error.message),
                                      if (_editing != null && jump) _dockControls(true, null),
                                      if (_editing case final message?)
                                        PopScope(
                                          canPop: false,
                                          child: TRChatComposer(
                                            key: ValueKey(message.id),
                                            controller: _editInput,
                                            focusNode: _editFocus,
                                            scope:
                                                '${l.chatQueueEdit} · ${queue.pending.indexWhere((m) => m.id == message.id) + 1}/${queue.pending.length}',
                                            scopeIcon: LucideIcons.pencil,
                                            attachments: [
                                              for (final file in message.attachments)
                                                TRChatAttachment(name: file.name),
                                            ],
                                            leading: TRIconButton(
                                              appearance: AppAction.cancel,
                                              label: l.commonCancel,
                                              icon: const Icon(LucideIcons.x),
                                              onPressed: _savingEdit == null ? _cancelEdit : null,
                                            ),
                                            sendLabel: l.commonSave,
                                            sendIcon: LucideIcons.save,
                                            canSendEmpty: message.attachments.isNotEmpty,
                                            enabled: _savingEdit == null,
                                            sendEnabled: _synced,
                                            // The composer clears on submit. Keep the edit until the server acknowledges it.
                                            onSend: (text) {
                                              _editInput.value = TextEditingValue(
                                                text: text,
                                                selection: TextSelection.collapsed(offset: text.length),
                                              );
                                              _saveEdit();
                                            },
                                          ),
                                        )
                                      else ...[
                                        if (jump ||
                                            queue.pending.isNotEmpty ||
                                            queue.paused ||
                                            tabs.isNotEmpty ||
                                            activeRuns.isNotEmpty ||
                                            goal != null ||
                                            _goalRequest > 0)
                                          _dockControls(
                                            jump,
                                            queue.pending.isEmpty &&
                                                    !queue.paused &&
                                                    tabs.isEmpty &&
                                                    activeRuns.isEmpty &&
                                                    goal == null &&
                                                    _goalRequest == 0
                                                ? null
                                                : QueuePanel(
                                                    browserCount: tabs.length,
                                                    browser:
                                                        tabs.isEmpty ||
                                                            conversation == null ||
                                                            browserApi == null
                                                        ? null
                                                        : (dismiss) => BrowserDock(
                                                            changes: _browserChanges.stream,
                                                            api: browserApi,
                                                            id: conversation,
                                                            tabs: tabs,
                                                            dismiss: dismiss,
                                                            stop: _running ? _stop : null,
                                                          ),
                                                    requestingEdit: _requestingEdit != null,
                                                    key: ValueKey(_open),
                                                    running: _running,
                                                    queue: queue,
                                                    goal: goal,
                                                    goalRequest: _goalRequest,
                                                    canResumeGoal: !_goalBusy,
                                                    onGoal: ready && !secureEntry && goal != null
                                                        ? (action) {
                                                            if (identical(goal, _goal)) {
                                                              _send('/goal ${action.name}', fromPanel: true);
                                                            }
                                                          }
                                                        : null,
                                                    activeCount: activeRuns.length,
                                                    awaitingApproval: activeRuns.any(
                                                      (r) => r.status == 'waiting_for_approval',
                                                    ),
                                                    agents: activeRuns.isEmpty
                                                        ? null
                                                        : (dismiss) => _AgentTasks(
                                                            dismissList: dismiss,
                                                            session: widget.session,
                                                            conversation: conversation,
                                                            approval: _approvalNeeded,
                                                            runs: activeRuns,
                                                            live: true,
                                                            onStopError: stopError,
                                                          ),
                                                    onChange:
                                                        _synced && _requestingEdit == null && !secureEntry
                                                        ? (change) => _changeQueue(queue, change)
                                                        : null,
                                                  ),
                                          ),
                                        TRInlineSuggestions<ChatCommand>(
                                          controller: _commands,
                                          open: choices.isNotEmpty,
                                          sessionKey: _input.text,
                                          semanticLabel: context.l10n.commandSuggestions,
                                          acceptOnTab: false,
                                          items: [
                                            for (final command in choices)
                                              TRInlineSuggestionItem(
                                                value: command,
                                                label: command.label,
                                                description: command.description,
                                                leading: Icon(
                                                  command == ChatCommand.help
                                                      ? LucideIcons.circleHelp
                                                      : LucideIcons.terminal,
                                                ),
                                                matchedIndices: List.generate(_input.text.length, (i) => i),
                                              ),
                                          ],
                                          onSelected: (item) {
                                            _input.clear();
                                            _send(item.label);
                                            _inputFocus.requestFocus();
                                          },
                                          child: ChatPaste(
                                            focus: _inputFocus,
                                            controller: _input,
                                            draft: canAttach ? _draft : null,
                                            builder: (menu, content) => ValueListenableBuilder(
                                              valueListenable: _input,
                                              builder: (context, value, _) {
                                                final hasDraft =
                                                    !secureEntry &&
                                                    (value.text.trim().isNotEmpty || _draft.hasFiles);
                                                // The editor animates height within a draft, never between conversations.
                                                return TRChatComposer(
                                                  key: ObjectKey(_current),
                                                  adaptive: true,
                                                  sendWhileComposing: true,
                                                  contextMenuBuilder: menu,
                                                  contentInsertionConfiguration: content,
                                                  leading: secureEntry || widget.session.isDemo
                                                      ? null
                                                      : _draft.menu(context),
                                                  attachments: _draft.chips(context),
                                                  canSendEmpty: _draft.hasFiles && _draft.ready,
                                                  accessory: ContextMeter(
                                                    usage: _meter.usage,
                                                    onReady: (open) => widget.session.onScenario(
                                                      context,
                                                      'chat.context',
                                                      open,
                                                    ),
                                                    compact: !ready || queueing || secureEntry
                                                        ? null
                                                        : () => _send('/compact'),
                                                  ),
                                                  sendLabel: queueing
                                                      ? _steerByDefault
                                                            ? context.l10n.chatSteer
                                                            : context.l10n.chatEnqueue
                                                      : context.l10n.requestSend,
                                                  stopLabel: context.l10n.chatStop,
                                                  loadingLabel: context.l10n.demoLoading,
                                                  controller: _input,
                                                  focusNode: _inputFocus,
                                                  enabled: !secureEntry,
                                                  running: _running && !hasDraft,
                                                  showStopProgress: _synced && !_approvalNeeded.value,
                                                  onStop: _synced && !_stopping ? _stop : null,
                                                  // The draft stays editable while the socket reconnects.
                                                  sendEnabled: canSend,
                                                  placeholder: composerHint(),
                                                  onSend: (text) {
                                                    // The composer clears its field before calling onSend.
                                                    if (queueing) {
                                                      final keys = HardwareKeyboard.instance;
                                                      _send(
                                                        text,
                                                        steer:
                                                            _running &&
                                                            !_queue.paused &&
                                                            (_steerByDefault !=
                                                                (keys.isControlPressed ||
                                                                    keys.isMetaPressed)),
                                                      );
                                                      return;
                                                    }
                                                    final choice = _commands.highlightedItem;
                                                    _send(
                                                      choice != null && choice.label.startsWith(text)
                                                          ? choice.label
                                                          : text,
                                                    );
                                                  },
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }

  void _pickSuggestion(String text) {
    _input.text = text;
    _input.selection = TextSelection.collapsed(offset: text.length);
    _inputFocus.requestFocus();
  }

  bool _branching = false;
  (String, int)? _pendingBranch;

  Future<void> _branch(int turn, bool regenerate, {_UserItem? edit}) async {
    final id = _open;
    if (!_synced || _branching || id == null) return;
    if (_running && (regenerate || turn >= _nextTurn - 1)) return;
    String? editedText;
    List<String>? keepAttachments;
    if (edit != null) {
      final result = await editMessage(context, edit.text, edit.files);
      if (result == null ||
          !mounted ||
          !_synced ||
          _open != id ||
          _running ||
          _branching ||
          !_items.contains(edit)) {
        return;
      }
      editedText = result.text;
      keepAttachments = result.keepAttachments;
    } else if (regenerate) {
      final last = _items.lastOrNull;
      final confirmed = await showTRAlertDialog<bool>(
        context: context,
        builder: (context) => TRAlertDialog(
          title: Text(context.l10n.chatRegenerate),
          description: Text(context.l10n.chatRepeatWarning),
          actions: [
            TRButton(
              appearance: AppAction.cancel,
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.l10n.commonCancel),
            ),
            TRButton(
              intent: AppAction.commit,
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.l10n.chatRegenerate),
            ),
          ],
        ),
      );
      if (confirmed != true ||
          !mounted ||
          !_synced ||
          _open != id ||
          _running ||
          _branching ||
          last != _items.lastOrNull) {
        return;
      }
    }
    setState(() {
      _branching = true;
      if (!regenerate) _pendingBranch = (id, turn);
    });
    try {
      final chat = await widget.session.api.branch(
        id,
        turn,
        regenerate: regenerate,
        editedText: editedText,
        keepAttachments: keepAttachments,
      );
      if (!mounted || regenerate) return;
      widget.session.addConversation(chat);
      if (id == _open) HomeShell.openConversation(context, chat.id);
    } on ApiException catch (e) {
      if (mounted && id == _open) setState(() => _items.add(_ErrorItem(e.message)));
    } finally {
      if (mounted) {
        setState(() {
          _branching = false;
          _pendingBranch = null;
        });
      }
    }
  }

  bool get _canRetryDraft {
    final failed = _rejected;
    if (failed == null || !_draft.ready || _input.text != failed.original) return false;
    final refs = _draft.toJson();
    return refs.length == failed.item.files.length &&
        failed.item.files.indexed.every((e) => refs[e.$1]['id'] == e.$2.id);
  }

  // Reserve only the height. The message determines which edge the actions hug.
  Widget _messageActions(List<Widget> actions) => actions.isEmpty
      ? SizedBox(height: TRControlMetrics.heightOf(UnumSize.secondary(context)))
      : Row(spacing: TRLayoutGap.toolbar, mainAxisSize: MainAxisSize.min, children: actions);

  Widget _messageAction({required String label, required Icon icon, required VoidCallback onPressed}) {
    return TRIconButton(
      label: label,
      appearance: AppAction.auxiliary,
      uiSize: UnumSize.secondary(context),
      icon: icon,
      onPressed: onPressed,
    );
  }

  Widget _userActions(int turn, _UserItem item, bool unanswered) {
    final local = item == _rejected?.item;
    final enabled = !_branching && !_running && _synced && _sending == null;
    final last = _items.lastOrNull;
    final retry = local || (unanswered && last is _ErrorItem && last.turnFailed);
    return _messageActions([
      if (retry && enabled && !_queueing && (!local || _canRetryDraft))
        _messageAction(
          label: context.l10n.routerRetry,
          icon: const Icon(LucideIcons.refreshCw),
          onPressed: () {
            if (!local) {
              if (!_queueing) _send(ChatCommand.resume.label);
            } else if (_rejected?.item == item && _canRetryDraft && _synced && !_running && !_branching) {
              final original = _rejected!.original;
              _input.clear();
              _send(original);
            }
          },
        ),
      if (item.text.isNotEmpty) CopyIconButton(text: item.text, label: context.l10n.chatCopyMessage),
      if (enabled && (local || _open != null))
        _messageAction(
          label: context.l10n.chatEditMessage,
          icon: const Icon(LucideIcons.pencil),
          onPressed: local ? _inputFocus.requestFocus : () => _branch(turn, true, edit: item),
        ),
    ]);
  }

  Widget _actions(int turn, String text, {required bool latest}) {
    final enabled = !_branching && _open != null && _synced && !(_running && latest);
    final actions = TRChatInset.actions(
      child: _messageActions([
        if (turn >= _turnStart && text.isNotEmpty)
          CopyIconButton(text: text, label: context.l10n.chatCopyMessage),
        if (_pendingBranch == (_open, turn)) ...[
          const TRSpinner(),
          Flexible(child: Semantics(liveRegion: true, child: TRText(context.l10n.chatBranching))),
        ],
        if (enabled)
          _messageAction(
            label: context.l10n.chatBranch,
            icon: const Icon(LucideIcons.gitBranch),
            onPressed: () => _branch(turn, false),
          ),
        if (enabled && !_running)
          _messageAction(
            label: context.l10n.chatRegenerate,
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: () => _branch(turn, true),
          ),
      ]),
    );
    final id = _open;
    if (!latest || _running || _loading || id == null) return actions;
    return ResultVisibility(
      session: widget.session,
      id: id,
      resultSeq: _resultSeq,
      refresh: _refreshResult,
      child: actions,
    );
  }
}

/// Keep empty states centered in the free space. In a conversation the
/// transcript scrolls behind the opaque editor; its edges fade into the pane.
class _ChatViewport extends StatelessWidget {
  const _ChatViewport({
    required this.floating,
    required this.jumpExtent,
    required this.transcript,
    required this.composer,
  });
  final bool floating;
  final double Function() jumpExtent;
  final Widget Function(double bottomInset) transcript;
  final Widget? composer;

  @override
  Widget build(BuildContext context) {
    // Only transcript scrolling drives the floating controls. Reattaching the
    // composer after a viewer closes also emits editor metrics at offset zero.
    final input = composer == null
        ? null
        : NotificationListener<ScrollMetricsNotification>(
            onNotification: (_) => true,
            child: NotificationListener<ScrollNotification>(onNotification: (_) => true, child: composer!),
          );
    if (!floating || input == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: transcript(0)),
          ?input,
        ],
      );
    }
    final surface = context.tinyrackTheme.surface;
    return CustomMultiChildLayout(
      delegate: _ViewportLayout(jumpExtent),
      children: [
        LayoutId(
          id: _Pane.history,
          child: LayoutBuilder(
            builder: (_, bounds) {
              // The lower bound is the unobscured height. Paint behind the dock
              // at full height, but reserve its exact overlap in the last page.
              return SizedBox.expand(child: transcript(bounds.maxHeight - bounds.minHeight));
            },
          ),
        ),
        LayoutId(
          id: _Pane.dock,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Text fades out above the controls and never shows between them.
              Positioned(
                left: 0,
                right: 0,
                top: -ChatLayout.composerFadeExtent,
                height: ChatLayout.composerFadeExtent,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [surface.withValues(alpha: 0), surface],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned.fill(child: ColoredBox(color: surface)),
              input,
            ],
          ),
        ),
      ],
    );
  }
}

enum _Pane { history, dock }

/// Lay out the real dock once, before building any scrollable. Changes inside
/// the editor invalidate this layout without a size notification or setState.
class _ViewportLayout extends MultiChildLayoutDelegate {
  _ViewportLayout(this.jumpExtent);
  final double Function() jumpExtent;

  @override
  void performLayout(Size size) {
    final bounds = BoxConstraints.tightFor(width: size.width);
    final dock = layoutChild(_Pane.dock, bounds);
    final bottom = size.height - dock.height;
    positionChild(_Pane.dock, Offset(0, bottom));
    layoutChild(
      _Pane.history,
      bounds.copyWith(minHeight: (bottom + jumpExtent()).clamp(0.0, size.height), maxHeight: size.height),
    );
  }

  @override
  bool shouldRelayout(_ViewportLayout oldDelegate) => jumpExtent != oldDelegate.jumpExtent;
}

// The shell keeps chat mounted behind settings and full-screen viewers.
// The keyed composer retains its editing state when the anchor is removed.
class _ComposerFeedback extends StatelessWidget {
  const _ComposerFeedback({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!TickerMode.valuesOf(context).enabled || ModalRoute.isCurrentOf(context) == false) return child;
    return TRFeedbackAnchor(child: child);
  }
}

/// Boot uses only public labels. Never mount a live composer or open a
/// socket until the stored session has been checked.
class ChatBootLoading extends StatelessWidget {
  const ChatBootLoading({required this.conversation, super.key});
  final bool conversation;

  @override
  Widget build(BuildContext context) => LoadingRegion(
    child: Column(
      children: [
        TRPaneHeader.standard(
          leadingAlignment: WindowPane.integrated(context)
              ? TRPaneHeaderLeadingAlignment.box
              : TRPaneHeaderLeadingAlignment.glyph,
          leading: TRPaneLeading.custom(HomeShell.menuButton),
          divider: false,
          trailing: TRPaneTrailing.icons(
            TRIconButton(
              label: context.l10n.modelChat,
              icon: const Icon(LucideIcons.cpu),
              appearance: AppAction.auxiliary,
              onPressed: null,
            ),
            TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)
                ? TRIconButton(
                    label: context.l10n.commonSearch,
                    icon: const Icon(LucideIcons.search),
                    appearance: AppAction.auxiliary,
                    onPressed: null,
                  )
                : null,
          ),
          title: conversation
              ? const TRPaneTitle.custom(LoadingLine(.38))
              : TRPaneTitle.text(context.l10n.chatNewConversation),
        ),
        Expanded(
          child: conversation
              ? const _DelayedReveal(delay: Duration(milliseconds: 150), child: TranscriptLoading())
              : const _EmptyState(),
        ),
        _centered(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              TRLayoutGap.pageInset,
              TRLayoutGap.inline,
              TRLayoutGap.pageInset,
              TRLayoutGap.pageInset,
            ),
            child: const LoadingField(),
          ),
        ),
      ],
    ),
  );
}

class _DelayedReveal extends StatefulWidget {
  const _DelayedReveal({required this.delay, required this.child});
  final Duration delay;
  final Widget child;
  @override
  State<_DelayedReveal> createState() => _DelayedRevealState();
}

class _DelayedRevealState extends State<_DelayedReveal> {
  Timer? _delay;
  bool _visible = false;
  @override
  void initState() {
    super.initState();
    _delay = Timer(widget.delay, () => setState(() => _visible = true));
  }

  @override
  void dispose() {
    _delay?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => !_visible
      ? const SizedBox.shrink()
      : TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TRMotion.fast,
          builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
          child: widget.child,
        );
}

class TranscriptLoading extends StatelessWidget {
  const TranscriptLoading({this.bottomInset = 0, super.key});
  final double bottomInset;

  @override
  Widget build(BuildContext context) => LoadingRegion(
    child: ListView(
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: ChatLayout.transcriptInsets(bottom: bottomInset),
      children: [
        for (final width in const [.65, .42]) ...[
          _centered(
            TRChatInset(
              child: Column(
                children: [
                  _userBubble(FractionallySizedBox(widthFactor: width, child: const LoadingLine(1))),
                  const ReplyActions(child: null),
                ],
              ),
            ),
          ),
          const SizedBox(height: ChatLayout.withinTurnGap),
          _centered(
            TRChatInset(
              child: Column(children: [const LoadingLine(.94), const LoadingLine(.86), LoadingLine(width)]),
            ),
          ),
          const SizedBox(height: ChatLayout.betweenTurnsGap),
        ],
      ],
    ),
  );
}

enum _LocationAction { general, add, more }

/// Project IDs are strings; the two actions never collide with a project ID.
class _ChatLocation extends StatelessWidget {
  const _ChatLocation({required this.session, required this.projectId, required this.enabled});
  final AppSession session;
  final String? projectId;
  final bool enabled;

  void _move(BuildContext context, String? target) {
    if (session.drafts.moveNew(projectId, target)) {
      context.go(target == null ? Routes.chat : Routes.project(target));
      return;
    }
    showTRAlertDialog<void>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.chatDraftConflict),
        actions: [TRButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.chatDone))],
      ),
    );
  }

  void _choose(BuildContext context, Object choice) {
    final navigator = Navigator.of(context, rootNavigator: true);
    afterOverlayPop(navigator, () async {
      if (!context.mounted) return;
      if (choice == _LocationAction.more) {
        try {
          await session.loadMoreProjects();
        } on ApiException catch (e) {
          if (context.mounted) TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
        }
      } else if (choice == _LocationAction.add) {
        final project = await showTREditor<Project>(
          context: context,
          builder: (_) => NewProjectDialog(session: session),
        );
        if (project == null || !context.mounted) return;
        afterOverlayPop(navigator, () {
          if (context.mounted) _move(context, project.id);
        });
      } else if (choice == _LocationAction.general) {
        _move(context, null);
      } else {
        _move(context, choice as String);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = projectId ?? _LocationAction.general;
    return TRSelect<Object>.controlled(
      uiSize: UnumSize.composer(context),
      value: value,
      enabled: enabled,
      appearance: TRFieldAppearance.ghost,
      leading: Icon(projectId == null ? LucideIcons.messageSquare : LucideIcons.folder),
      placeholder: l.homeProjects,
      presentation: TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)
          ? const TRSelectPresentation.sheet(maxExtent: .85)
          : const TRSelectPresentation.layer(
              placement: TRLayerPlacement.topStart,
              width: TRLayerWidth.fixed(TRMeasurements.measureXl),
            ),
      items: [
        TRSelectItem(
          value: _LocationAction.general,
          label: l.chatGeneral,
          leading: const Icon(LucideIcons.messageSquare),
          trailing: projectId == null ? const Icon(LucideIcons.check) : null,
        ),
        for (final p in session.projects ?? const <Project>[])
          TRSelectItem(
            value: p.id,
            label: p.name,
            description: '${session.environmentName(p.env)} · ${p.path}',
            leading: const Icon(LucideIcons.folder),
            trailing: projectId == p.id ? const Icon(LucideIcons.check) : null,
          ),
        if (session.hasMoreProjects)
          TRSelectItem(
            value: _LocationAction.more,
            label: l.commonLoadMore,
            leading: const Icon(LucideIcons.listPlus),
          ),
        TRSelectItem(
          value: _LocationAction.add,
          label: l.homeNewProject,
          leading: const Icon(LucideIcons.folderPlus),
        ),
      ],
      onValueChange: (choice) {
        if (choice != null && choice != value) _choose(context, choice);
      },
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({this.project});
  final Project? project;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final project = this.project;
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.all(TRLayoutGap.pageInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: constraints.maxHeight - const EdgeInsets.all(TRLayoutGap.pageInset).vertical,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: TRMeasurements.readingWidth),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: TRLayoutGap.section,
                children: [
                  Icon(
                    LucideIcons.sparkles,
                    color: colors.primaryForeground,
                    size: ChatLayout.welcomeIconSize,
                  ),
                  AppText.pageTitle(context.l10n.chatHowCanIHelp, align: TRTextAlign.center),
                  if (project != null)
                    AppText.secondary(
                      context.l10n.chatProjectScope(project.name.toString()),
                      align: TRTextAlign.center,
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

/// A browser screenshot in the transcript. Tap to see it full size.
class _Screenshot extends StatelessWidget {
  const _Screenshot({required this.bytes, required this.ratio});
  final double? ratio;

  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    final theme = context.tinyrackTheme;
    final image = Image.memory(bytes, gaplessPlayback: true, filterQuality: FilterQuality.medium);
    return Semantics(
      button: true,
      label: context.l10n.chatBrowserScreenshot,
      child: TRPressTarget(
        onTap: () => viewFile(context, FileSource.memory('screenshot.jpg', bytes)),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: TRMeasurements.inlinePanelWidth),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                border: Border.all(color: theme.border),
                borderRadius: const BorderRadius.all(TRRadii.large),
              ),
              child: ClipRRect(
                borderRadius: const BorderRadius.all(TRRadii.large),
                child: ratio == null ? image : AspectRatio(aspectRatio: ratio!, child: image),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
