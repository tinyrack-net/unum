import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:go_router/go_router.dart';

import '../core_client.dart';
import '../connection_monitor.dart';
import '../pages/home_shell.dart';
import '../pages/project_dialog.dart';
import '../overlay_history_stub.dart' if (dart.library.js_interop) '../overlay_history_web.dart';
import '../router.dart';
import '../pages/settings_page.dart' show SettingsCategory;
import '../session.dart';
import '../demo/demo_session.dart';
import '../widgets.dart' show secondaryActionSize;
import '../loading.dart';
import 'activity.dart';
import 'commands.dart';
import 'attachments.dart';
import 'drafts.dart';
import '../files/viewer.dart';
import 'context_meter.dart';
import 'context_state.dart';

import 'file_drop.dart';

import 'package:flutter/services.dart' show HardwareKeyboard;

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey, KeyEvent;

import 'chat_markdown.dart';
import 'streaming_reply.dart';
import 'request_card.dart';
import 'result_visibility.dart';
import 'model_picker.dart';

sealed class _Item {}

class _UserItem extends _Item {
  _UserItem(this.text, this.files);
  final List<ChatAttachment> files;
  final String text;
}

class _AssistantItem extends _Item {
  _AssistantItem(String initial) : live = ValueNotifier(initial);
  final ValueNotifier<String> live;
  String get text => live.value;
  set text(String value) => live.value = value;
}

class _ThoughtItem extends _Item {
  _ThoughtItem(this.seconds);
  final int seconds;
}

class _SummaryItem extends _Item {
  _SummaryItem(this.id, this.text, {this.checkpoint});
  final Checkpoint? checkpoint;
  factory _SummaryItem.compacted(Checkpoint cp) =>
      _SummaryItem('compact-${cp.coveredUntil}', cp.summary, checkpoint: cp);
  final String id;
  String text;
  bool open = false;
}

class _RunItem extends _Item {
  _RunItem(this.run);
  SubagentRun run;
  bool open = false;
}

class _ToolItem extends _Item {
  _ToolItem(this.id, this.name, this.arguments, {this.ok, this.output}) {
    if (output != null) finish(ok, output!);
  }

  void finish(bool? success, String result) {
    ok = success;
    output = result;
    // A successful transport can carry a failed test report.
    if (success == true && name == 'dry_run') {
      try {
        final report = jsonDecode(result);
        if (report is Map && report['ok'] == false) ok = false;
      } on FormatException {
        // Older transcripts may contain plain text.
      }
    }
  }

  final String id;
  final String name;
  final Object? arguments;
  bool? ok;
  String? output;

  // ListView recycles off-screen rows. Keep explicit choices with the call,
  // including when a second call turns an open single row into a group.
  bool detailsOpen = false;
  bool? groupOpen;

  bool get cancelled => output == 'Cancelled by the user.';
  TRChatToolStatus get status {
    if (ok == null) return TRChatToolStatus.running;
    final result = output ?? '';
    if (cancelled || result.startsWith('The user denied') || result.startsWith("error: the user's policy")) {
      return TRChatToolStatus.denied;
    }
    return ok! ? TRChatToolStatus.succeeded : TRChatToolStatus.failed;
  }
}

class _ErrorItem extends _Item {
  _ErrorItem(this.message);
  final String message;
}

class _RequestItem extends _Item {
  _RequestItem(this.id, this.request, this.state);
  final String id;
  final AgentRequest request;
  RequestState state;
}

class _AttachmentItem extends _Item {
  _AttachmentItem(this.file);
  final ChatAttachment file;
}

class _ImageItem extends _Item {
  _ImageItem(String data, this.ratio) : bytes = base64Decode(data);
  final double? ratio;
  final Uint8List bytes;
}

class _CommandItem extends _Item {
  _CommandItem(this.text);
  final String text;
}

class _NoticeItem extends _Item {
  _NoticeItem(this.message);
  final String message;
}

enum _Link { connecting, online, offline }

class _TranscriptController extends ScrollController {
  _TranscriptController(this.follow) : super(keepScrollOffset: false);

  final bool Function() follow;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _TranscriptPosition(physics: physics, context: context, oldPosition: oldPosition, follow: follow);
}

class _TranscriptPosition extends ScrollPositionWithSingleContext {
  _TranscriptPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.follow,
  }) : super(keepScrollOffset: false);

  final bool Function() follow;

  // Resolve the bottom during layout, including the very first layout when
  // ScrollPhysics.adjustPositionForNewDimensions isn't called yet. Returning
  // false remeasures the lazy rows at the corrected offset before paint.
  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (follow() && !isScrollingNotifier.value && maxScrollExtent.isFinite && pixels != maxScrollExtent) {
      correctPixels(maxScrollExtent);
      return false;
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// One conversation (or a new chat when [conversationId] is null).
///
/// The page owns one socket for its lifetime. Switching conversations sends
/// `open` on the same socket; the server replays the transcript and, when a
/// turn is still running, keeps streaming it.
class ChatPage extends StatefulWidget {
  const ChatPage({required this.session, required this.conversationId, this.projectId, super.key});

  final AppSession session;
  final String? conversationId;

  /// For a new chat: the project it starts in (null for a global chat).
  final String? projectId;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with _TranscriptRendering implements RequestResponder {
  @override
  RequestResponder get _responder => this;
  ChatConnection? _conn;
  StreamSubscription<CoreEvent>? _sub;

  late final _store = widget.session.drafts;
  late ChatDraft _current;
  DraftAttachments get _draft => _current.files;
  ({ChatDraft draft, _UserItem item})? _sending;

  void _bindDraft(String? id, {bool initial = false}) {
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
    pending.draft.finish(accepted: accepted);
    if (!accepted && update && pending.draft == _current) {
      _input.value = _current.value;
      _items.remove(pending.item);
    }
  }

  void _draftChanged() {
    if (mounted) setState(() {});
  }

  bool _paste(KeyEvent e) {
    if (widget.session.isDemo) return false;
    final keyboard = HardwareKeyboard.instance;
    if (_inputFocus.hasFocus &&
        e is KeyDownEvent &&
        e.logicalKey == LogicalKeyboardKey.keyV &&
        (keyboard.isControlPressed || keyboard.isMetaPressed)) {
      unawaited(_draft.paste());
    }
    return false;
  }

  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  bool _loading = false;

  late final ConnectionMonitor _monitor = ConnectionMonitor(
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
    if (!_meter.opening && _monitor.online && !_running && !_loading) _openChat(reconnect: true);
  }

  /// The conversation's model; null for a new chat, which starts with the
  /// default model.
  ModelSelection? _savedModel;

  /// A model the user chose that the server has not saved yet.
  ModelSelection? _pendingModel;

  /// No provider is configured yet: the chat offers model setup instead of
  /// the composer.
  bool _needsModel = false;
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
        _needsModel = data.providers.isEmpty;
        if (_pendingModel != null && !data.providers.any((p) => p.id == _pendingModel!.provider)) {
          _pendingModel = null;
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
    _requestedSeq = widget.session.activity[_open]?.resultSeq ?? 0;
    final requestId = _meter.open(_open, reconnect: reconnect);
    if (_link != _Link.online) return;
    _refreshPending = false;
    _conn?.open(
      _open,
      requestId: requestId,
      project: _open == null ? widget.projectId : null,
      selection: _pendingModel,
    );
  }

  final _commands = TRInlineSuggestionsController<ChatCommand>();
  bool _lastSlash = false;

  KeyEventResult _commandKey(FocusNode node, KeyEvent event) {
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
    HardwareKeyboard.instance.addHandler(_paste);
    _providerRevision.addListener(_onProvidersChanged);
    _checkProviders();
    _bindDraft(widget.conversationId, initial: true);
    _input.addListener(() {
      _current.edit(_input.value);
      if (_input.text.startsWith('/') || _lastSlash) {
        setState(() {
          _lastSlash = _input.text.startsWith('/');
        });
      }
    });
    _scroll.addListener(_onScroll);
    _open = widget.conversationId;
    _loading = _open != null;
    _monitor.start();
  }

  @override
  void didUpdateWidget(ChatPage old) {
    super.didUpdateWidget(old);
    final id = widget.conversationId;
    if (id == null && _open == null && widget.projectId != old.projectId) {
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
    }
  }

  @override
  void dispose() {
    _providerRevision.removeListener(_onProvidersChanged);
    HardwareKeyboard.instance.removeHandler(_paste);
    _draft.removeListener(_draftChanged);
    _finishSend(accepted: false, update: false);
    _current.flush();
    _monitor.dispose();
    _sub?.cancel();
    _conn?.close();
    _commands.dispose();
    _input.dispose();
    _inputFocus.dispose();
    _paintTimer?.cancel();

    super.dispose();
  }

  Future<void> _connect() async {
    _finishSend(accepted: false);
    unawaited(_sub?.cancel());
    unawaited(_conn?.close());
    // A retry can fire after changeServer clears the session but before disposal.
    final config = widget.session.config;
    if (config == null) return;
    final conn = ChatConnection(config, onReceive: _monitor.received);
    _conn = conn;
    _sub = conn.events.listen(_onEvent);
    try {
      await conn.connect();
      if (!mounted || !identical(conn, _conn)) return;
      _monitor.connected();
      _openChat(reconnect: true);
    } catch (_) {
      if (identical(conn, _conn)) _monitor.lost();
    }
  }

  /// Follows [id] on the socket. Focus is left alone: re-requesting it while
  /// the user is already typing restarts the text input connection on the web
  /// and drops the keystroke in flight.
  void _switchTo(String? id) {
    _flushText();
    _bindDraft(id);
    _open = id;
    _resultSeq = 0;
    setState(() {
      _anchor = null;
      _items.clear();
      _expandedBatches.clear();
      _activity = null;
      _running = false;
      _loading = id != null;
      _following.value = true;
    });
    _openChat();
  }

  /// The project of the open conversation, or of the new chat.
  Project? get _project {
    final id = _open;
    final pid = id == null
        ? widget.projectId
        : widget.session.conversations?.where((c) => c.id == id).firstOrNull?.project;
    return widget.session.project(pid);
  }

  /// Only user scrolling should interrupt a return to the newest message.
  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final atBottom = pos.extentAfter <= 1;
    final byUser = pos.userScrollDirection != ScrollDirection.idle;
    if (atBottom && !_following.value && pos.userScrollDirection == ScrollDirection.reverse) {
      _following.value = true;
    } else if (!atBottom && _following.value && byUser) {
      _following.value = false;
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_following.value) return;
      final pos = _scroll.position;
      // A long animated jump targets a stale estimate when large, unbuilt
      // messages enter the viewport. Jump idle so the position can correct
      // the estimate during layout before painting the destination.
      if (MediaQuery.disableAnimationsOf(context) || pos.extentAfter > pos.viewportDimension * 2) {
        _scroll.jumpTo(pos.maxScrollExtent);
      } else if (pos.extentAfter > 0) {
        _scroll.animateTo(pos.maxScrollExtent, duration: TRMotion.normal, curve: TRMotion.standard);
      }
    });
  }

  // Coalesce socket bursts without polling. A structural event always sees
  // the canonical text, even when it precedes the next display tick.
  final _pendingText = StringBuffer();
  _AssistantItem? _pendingOwner;
  Timer? _paintTimer;
  void _flushText() {
    _paintTimer?.cancel();
    _paintTimer = null;
    if (_pendingText.isEmpty) return;
    _pendingOwner!.text += _pendingText.toString();
    _pendingOwner = null;
    _pendingText.clear();
  }

  void _onEvent(CoreEvent e) {
    // Ignore queued transcript frames before batching text, but always settle
    // an outstanding send against its original draft.
    if (_meter.opening &&
        e is! Opened &&
        e is! CoreError &&
        !(_sending != null && (e is Created || e is TurnActivity))) {
      return;
    }
    final last = _items.lastOrNull;
    if (e is AssistantDelta && last is _AssistantItem && last.text.trim().isNotEmpty) {
      _pendingOwner = last;
      _pendingText.write(e.text);
      _paintTimer ??= Timer(const Duration(milliseconds: 48), _flushText);
      return;
    }
    if (e is TurnActivity && _running && _activity?.phase == e.phase && _activity?.tool == e.tool) {
      _activity = e;
      return;
    }
    if (e is SummaryDelta && last is _SummaryItem && last.id == e.id && !last.open) {
      last.text += e.text;
      return;
    }
    _flushText();
    if (e is CoreError && e.message == ChatConnection.disconnected) {
      setState(() => _finishSend(accepted: false));
      _monitor.lost();
      return;
    }
    if (_link != _Link.online) return;
    if (e is Opened) {
      if (!_meter.opened(e)) return;
    } else if (e is ContextUsage) {
      if (!_meter.update(e)) return;
    }
    setState(() {
      switch (e) {
        case Opened(:final items, :final running):
          _anchor = null;
          if (_sending != null && _sending!.draft != _current) _finishSend();
          _savedModel = ModelSelection.restore(items);
          if (running) _pendingModel = null;
          _items
            ..clear()
            ..addAll(items.map(_fromTranscript));
          if (!running && (e.revision == null || _refreshPending)) _previewUsage();
          _resultSeq = e.resultSeq ?? _requestedSeq;
          _running = running;
          _activity = e.activity;
          _loading = false;
        case ContextChanged():
          _refreshPending = true;
          if (!_running) _previewUsage();
        case ContextUsage():
          break;
        case Compacted(:final checkpoint):
          _items.add(_SummaryItem.compacted(checkpoint));
        case CommandResult(:final text):
          if (_activity == null) _running = false;
          _items.add(_CommandItem(text));
        case Created(:final conversation):
          final origin = _sending?.draft;
          if (origin == null) return;
          _store.created(origin, conversation.id);
          widget.session.addConversation(conversation);
          if (origin != _current) return;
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
          _items.add(_AssistantItem(''));
        case AssistantDelta(:final text):
          final last = _items.lastOrNull;
          if (last is _AssistantItem) {
            last.text += text;
          } else {
            _items.add(_AssistantItem(text));
          }
        case SubagentEvent(:final run):
          final existing = _items.whereType<_RunItem>().where((i) => i.run.id == run.id).firstOrNull;
          if (existing == null) {
            _items.add(_RunItem(run));
          } else {
            existing.run = run;
          }
        case ToolCallEvent(:final id, :final name, :final arguments):
          _items.add(_ToolItem(id, name, arguments));
        case ToolResultEvent(:final id, :final ok, :final output):
          for (final item in _items.whereType<_ToolItem>()) {
            if (item.id == id) {
              item.finish(ok, output);
            }
          }
        case RequestEvent(:final id, :final request):
          _items.add(_RequestItem(id, request, const RequestPending()));
        case AssistantAttachmentEvent(:final file):
          _items.add(_AttachmentItem(file));
        case ImageEvent(:final data, :final ratio):
          _items.add(_ImageItem(data, ratio));
        case RequestUpdated(:final id, :final state):
          for (final item in _items.whereType<_RequestItem>()) {
            if (item.id == id) item.state = state;
          }
        case TurnDone(:final stopped):
          _finishSend();
          _resultSeq = e.resultSeq ?? _resultSeq;
          _activity = null;
          _running = false;
          _items.removeWhere((i) => i is _AssistantItem && i.text.trim().isEmpty);
          if (_refreshPending || _meter.usage == null) _previewUsage();
          if (stopped) _items.add(_NoticeItem(context.l10n.chatStopped));
          final id = _open;
          if (id != null) widget.session.touchConversation(id);
        case CoreError(:final message):
          final otherDraft = _sending != null && _sending!.draft != _current;
          _finishSend(accepted: false);
          if (otherDraft) return;
          if (_activity == null) {
            _running = false;
            if (!_meter.opening && _refreshPending) _previewUsage();
          }
          _items.add(_ErrorItem(message));
          _loading = false;
      }
    });
  }

  void _chooseModel(ModelChoice choice) {
    final result = ModelSelection(choice.provider, choice.model);
    setState(() {
      _pendingModel = result;
      _meter.invalidatePreview(clear: true);
      _previewUsage();
    });
  }

  void _send(String text) {
    if (_sending != null || _loading || _meter.opening || _running || _link != _Link.online) return;
    if (_open == null && widget.projectId != null && _project == null) return;
    final parsed = parseCommand(text);
    if (parsed != null || text == '/') {
      final command = parsed?.command ?? (text == '/' ? ChatCommand.help : null);
      final args = parsed?.args ?? '';
      if (command == null || (command != ChatCommand.compact && args.isNotEmpty)) {
        setState(() => _items.add(_CommandItem(context.l10n.chatUnknownCommand)));
        _scrollToBottom();
        return;
      }
      setState(() {
        _running = true;
        _following.value = true;
      });
      if (command != ChatCommand.help) _meter.invalidatePreview();
      _conn?.execute(command, args, _pendingModel);
      _scrollToBottom();
      return;
    }
    final original = text;
    if (text.startsWith('//')) text = text.substring(1);
    if (!_draft.ready) return;
    final files = _current.submit(original);
    final item = _UserItem(text, files);
    _sending = (draft: _current, item: item);
    setState(() {
      _anchor = item;
      _items.add(item);
      _activity = null;
      _running = true;
      _following.value = true;
    });
    _meter.invalidatePreview();
    try {
      _conn!.send(text, selection: _pendingModel, attachments: files);
    } catch (_) {
      _onEvent(const CoreError(ChatConnection.disconnected));
    }
    _scrollToBottom();
  }

  void _stop() => _conn?.stop();

  // RequestResponder: answers go out on the socket; the server's
  // request_updated event updates the card on every device.
  @override
  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) =>
      _conn?.approve(request, scope: scope);
  @override
  void deny(String request) => _conn?.deny(request);
  @override
  void choose(String request, int option) => _conn?.choose(request, option);
  @override
  void dismiss(String request) => _conn?.dismiss(request);
  @override
  void connected(String request) {
    _conn?.connected(request);
    widget.session.notifyMcpChanged();
  }

  @override
  void connectionFailed(String request) {
    _conn?.connectionFailed(request);
    widget.session.notifyMcpChanged();
  }

  @override
  CoreApi get api => widget.session.api;
  @override
  void submitForm(String request, Map<String, Object?> values) => _conn?.submitForm(request, values);
  @override
  void linkDone(String request) => _conn?.linkDone(request);
  @override
  void verify(String request, List<int> sealedCode) => _conn?.verify(request, sealedCode);

  @override
  void submitCredential(String request, Map<String, String> fields) =>
      _conn?.submitCredential(request, fields);

  @override
  Widget build(BuildContext context) =>
      FileWorkspace(key: ValueKey(widget.conversationId), child: _conversation(context));

  Widget _conversation(BuildContext context) {
    final empty = _items.isEmpty && !_loading;
    final secureEntry = _items.whereType<_RequestItem>().any(
      (item) =>
          item.state is RequestPending &&
          (item.request is VerificationRequest ||
              item.request is CredentialRequest ||
              item.request is BrowserHelpRequest),
    );
    final title = widget.session.conversations?.where((c) => c.id == _open).firstOrNull?.title;
    final project = _project;
    final missingProject = _open == null && widget.projectId != null && project == null;
    final ready =
        _sending == null && _link == _Link.online && !_meter.opening && !_loading && !missingProject;
    final canSend = ready && _draft.ready;
    final choices = !secureEntry && !_running && canSend && !_input.value.composing.isValid
        ? suggestions(_input.text)
        : const <ChatCommand>[];
    return TRFloatingPane(
      key: ValueKey(_loading || empty),
      keepTitle: _link != _Link.online,
      header: TRPaneHeader(
        leading: HomeShell.menuButton,
        title: Row(
          children: [
            Expanded(
              child: _loading && title == null
                  ? const LoadingRegion(child: LoadingLine(.42))
                  : Text(
                      title ?? context.l10n.chatNewConversation,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
            ),
            TRChatConnectionDot(
              state: switch (_link) {
                _Link.online => TRChatConnection.connected,
                _Link.connecting => TRChatConnection.connecting,
                _Link.offline => TRChatConnection.disconnected,
              },
              label: switch (_link) {
                _Link.online => context.l10n.requestConnected,
                _Link.offline => context.l10n.chatOfflineReconnecting,
                _Link.connecting => context.l10n.chatConnecting,
              },
            ),
          ],
        ),
      ),
      body: Builder(
        builder: (context) => Padding(
          padding: _loading || empty
              ? EdgeInsets.only(top: TRFloatingPane.topInsetOf(context))
              : EdgeInsets.zero,
          child: ChatFileDrop(
            enabled: !secureEntry && !_needsModel && !widget.session.isDemo,
            conversation: (_open, widget.projectId),
            onFiles: (files) {
              _inputFocus.requestFocus();
              return _draft.add(files);
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: _loading && _link == _Link.offline
                      ? Center(
                          child: TRButton(onPressed: _monitor.start, child: Text(context.l10n.routerRetry)),
                        )
                      : _loading
                      ? const _DelayedReveal(delay: Duration(milliseconds: 150), child: TranscriptLoading())
                      : empty
                      ? _needsModel
                            ? Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: TRSpacing.medium,
                                  children: [
                                    TRText(context.l10n.setupChatHint),
                                    TRButton(
                                      intent: TRIntent.primary,
                                      onPressed: () =>
                                          context.go(Routes.settingsCategory(SettingsCategory.model)),
                                      child: Text(context.l10n.setupModel),
                                    ),
                                  ],
                                ),
                              )
                            : _EmptyState(onPick: _pickSuggestion, project: project)
                      : Stack(
                          fit: StackFit.expand,
                          children: [
                            // Evicting a focused SelectionArea must not restore focus to the composer.
                            FocusScope(
                              child: ValueListenableBuilder<bool>(
                                valueListenable: widget.session.groupTools,
                                builder: (context, grouped, _) => _transcript(context, grouped),
                              ),
                            ),
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: ValueListenableBuilder<bool>(
                                valueListenable: _following,
                                builder: (_, following, _) => TRChatJumpButton(
                                  visible: !following,
                                  label: context.l10n.chatScrollToLatest,
                                  onPressed: () {
                                    _following.value = true;
                                    _scrollToBottom();
                                  },
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
                if (!_needsModel)
                  _centered(
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        TRSpacing.extraLarge,
                        TRSpacing.small,
                        TRSpacing.extraLarge,
                        TRSpacing.large,
                      ),
                      child: Focus(
                        canRequestFocus: false,
                        onKeyEvent: _commandKey,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          spacing: TRSpacing.small,
                          children: [
                            if (_open == null)
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: _ChatLocation(
                                  session: widget.session,
                                  projectId: widget.projectId,
                                  enabled: !_running,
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
                              child: TRChatComposer(
                                leading: secureEntry || widget.session.isDemo ? null : _draft.menu(context),
                                attachments: _draft.chips(context),
                                canSendEmpty: _draft.hasFiles && _draft.ready,
                                accessory: ContextMeter(
                                  usage: _meter.usage,
                                  onReady: (open) => widget.session.onScenario(context, 'chat.context', open),
                                  compact: !ready || _running || secureEntry ? null : () => _send('/compact'),
                                ),
                                sendLabel: context.l10n.requestSend,
                                stopLabel: context.l10n.chatStop,
                                controller: _input,
                                focusNode: _inputFocus,
                                enabled: !secureEntry,
                                running: _running,
                                onStop: _stop,
                                // The draft stays editable while the socket reconnects.
                                sendEnabled: canSend,
                                placeholder: secureEntry
                                    ? (_items.whereType<_RequestItem>().any(
                                            (i) =>
                                                i.state is RequestPending && i.request is BrowserHelpRequest,
                                          )
                                          ? context.l10n.chatOpenTheBrowserAbove
                                          : context.l10n.chatUseTheSecureFormAbove)
                                    : context.l10n.chatMessageUnum,
                                toolbar: ModelSelect(
                                  key: ValueKey(_providerRevision.value),
                                  session: widget.session,
                                  compact: true,
                                  value: switch (_pendingModel ?? _savedModel) {
                                    final s? => (provider: s.provider, model: s.model),
                                    null => null,
                                  },
                                  enabled: !_running && !_loading && !secureEntry,
                                  onChanged: _chooseModel,
                                ),
                                scope: _open == null || project == null
                                    ? null
                                    : '${project.name} · ${project.env}:${project.path}',
                                scopeIcon: project == null ? null : LucideIcons.folder,
                                onSend: (text) {
                                  // The composer clears its field before calling onSend.
                                  final choice = _commands.highlightedItem;
                                  _send(
                                    choice != null && choice.label.startsWith(text) ? choice.label : text,
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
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

  Future<void> _branch(int turn, bool regenerate) async {
    final id = _open;
    if (_branching || id == null || _running) return;
    if (regenerate) {
      final confirmed = await showTRAlertDialog<bool>(
        context: context,
        builder: (context) => TRAlertDialog(
          title: Text(context.l10n.chatRegenerate),
          description: Text(context.l10n.chatRepeatWarning),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.l10n.commonCancel),
            ),
            TRButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.chatRegenerate)),
          ],
        ),
      );
      if (confirmed != true || !mounted || _open != id || _running || _branching) return;
    }
    setState(() => _branching = true);
    try {
      final chat = await widget.session.api.branch(id, turn, regenerate: regenerate);
      if (!mounted) return;
      widget.session.addConversation(chat);
      if (id == _open) HomeShell.openConversation(context, chat.id);
    } on ApiException catch (e) {
      if (mounted && id == _open) setState(() => _items.add(_ErrorItem(e.message)));
    } finally {
      if (mounted) setState(() => _branching = false);
    }
  }

  @override
  Widget _actions(int turn, String text, {required bool latest}) {
    final enabled = !_branching && !_running && _open != null && _link == _Link.online;
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (text.isNotEmpty) CopyIconButton(text: text, label: context.l10n.chatCopyMessage),
        TRIconButton(
          label: context.l10n.chatBranch,
          appearance: TRAppearance.ghost,
          uiSize: secondaryActionSize(context),
          icon: const Icon(LucideIcons.gitBranch),
          onPressed: enabled ? () => _branch(turn, false) : null,
        ),
        TRIconButton(
          label: context.l10n.chatRegenerate,
          appearance: TRAppearance.ghost,
          uiSize: secondaryActionSize(context),
          icon: const Icon(LucideIcons.refreshCw),
          onPressed: enabled ? () => _branch(turn, true) : null,
        ),
      ],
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

/// Displays a snapshot without opening a socket or binding a draft, composer,
/// model picker or any live request handlers.
class ReadOnlyTranscript extends StatefulWidget {
  const ReadOnlyTranscript({required this.session, required this.items, super.key});
  final AppSession session;
  final List<TranscriptItem> items;
  @override
  State<ReadOnlyTranscript> createState() => _ReadOnlyTranscriptState();
}

class _ReadOnlyTranscriptState extends State<ReadOnlyTranscript> with _TranscriptRendering {
  @override
  CoreApi get api => widget.session.api;
  @override
  RequestResponder? get _responder => null;

  @override
  void initState() {
    super.initState();
    _following.value = false;
    _items.addAll(widget.items.map(_fromTranscript));
  }

  @override
  Widget _actions(int turn, String text, {required bool latest}) =>
      CopyIconButton(text: text, label: context.l10n.chatCopyMessage);

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.session.groupTools,
    builder: (context, grouped, _) => _transcript(context, grouped),
  );
}

mixin _TranscriptRendering<T extends StatefulWidget> on State<T> {
  CoreApi get api;
  RequestResponder? get _responder;
  Widget _actions(int turn, String text, {required bool latest});
  final _items = <_Item>[];
  _Link _link = _Link.connecting;
  late final _scroll = _TranscriptController(() => _following.value);
  final _following = ValueNotifier(true);
  // Only a locally submitted question gets a viewport. Replayed history
  // continues to open at its real end, without any trailing blank space.
  _UserItem? _anchor;
  bool _running = false;
  TurnActivity? _activity;

  @override
  void dispose() {
    _scroll.dispose();
    _following.dispose();
    super.dispose();
  }

  _Item _fromTranscript(TranscriptItem i) => switch (i) {
    UserItem(:final text, :final attachments) => _UserItem(text, attachments),
    CompactItem(:final checkpoint) => _SummaryItem.compacted(checkpoint),
    ThoughtItem(:final seconds) => _ThoughtItem(seconds),
    SummaryItem(:final id, :final text) => _SummaryItem(id, text),
    AssistantItem(:final text) => _AssistantItem(text),
    SubagentItem(:final run) => _RunItem(run),
    ToolItem(:final id, :final name, :final arguments, :final ok, :final output) => _ToolItem(
      id,
      name,
      arguments,
      ok: ok,
      output: output,
    ),
    ErrorItem(:final message) => _ErrorItem(message),
    RequestItem(:final id, :final request, :final state) => _RequestItem(id, request, state),
    AssistantAttachmentItem(:final file) => _AttachmentItem(file),
    ImageItem(:final data, :final ratio) => _ImageItem(data, ratio),
  };

  void _inspectActivity() {
    // Opening details is a reading action, not new output. Don't jump past
    // the command to the bottom of its result.
    if (_responder == null || !_following.value) return;
    _following.value = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients && _scroll.position.extentAfter <= 1) {
        _following.value = true;
      }
    });
  }

  final _expandedBatches = <String, bool>{};
  Widget _batchCard(List<_RunItem> children) {
    final id = children.first.run.batch;
    final runs = children.map((child) => child.run);
    final pending = runs.where((r) => r.active).length;
    final failed = runs.where((r) => !r.active && r.status != 'completed').length;
    final count = children.length;
    final tokens = runs.fold<int>(0, (n, r) => n + r.inputTokens + r.outputTokens);
    final approx = runs.any((r) => r.estimated) ? '≈' : '';
    final status = pending > 0
        ? TRChatToolStatus.running
        : failed > 0
        ? TRChatToolStatus.failed
        : TRChatToolStatus.succeeded;
    final label = pending > 0
        ? context.l10n.agentsProgress((count - pending).toString(), (count).toString())
        : failed > 0
        ? context.l10n.agentsIncomplete((failed).toString())
        : context.l10n.agentsCompleted((count).toString());
    return TRChatToolDisclosure(
      key: ValueKey(id),
      icon: LucideIcons.network,
      label: context.l10n.agentsSummary((label).toString()),
      status: status,
      statusLabel: tokens == 0 ? '' : context.l10n.agentsTokens((approx).toString(), (tokens).toString()),
      compactSuccess: false,
      open: _expandedBatches[id] ?? (pending > 0 || failed > 0),
      onOpenChange: (open) {
        if (open) _inspectActivity();
        setState(() => _expandedBatches[id] = open);
      },
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.small,
        children: [
          if (_responder != null && pending > 0)
            TRButton(
              onPressed: () async {
                try {
                  await Future.wait([
                    for (final r in runs)
                      if (r.active) api.stopSubagent(r.id),
                  ]);
                } on ApiException catch (e) {
                  if (mounted) setState(() => _items.add(_ErrorItem(e.message)));
                }
              },
              child: Text(context.l10n.agentsStopAll),
            ),
          for (final child in children) _runCard(child),
        ],
      ),
    );
  }

  Widget _runCard(_RunItem child) {
    final run = child.run;
    final status = run.active
        ? TRChatToolStatus.running
        : switch (run.status) {
            'completed' => TRChatToolStatus.succeeded,
            'cancelled' => TRChatToolStatus.denied,
            _ => TRChatToolStatus.failed,
          };
    final current = run.activity.lastOrNull;
    final label = run.status == 'running' && current?['ok'] == null && current != null
        ? describeAction(current['tool'] as String, current['arguments'], messages: context.l10n).label
        : context.l10n.statusLabel(run.status);
    return TRChatToolDisclosure(
      key: ValueKey(run.id),
      icon: LucideIcons.network,
      label: '${run.agent} · ${run.title}',
      status: status,
      statusLabel: label,
      compactSuccess: true,
      open: child.open,
      onOpenChange: (open) {
        if (open) _inspectActivity();
        setState(() => child.open = open);
      },
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: TRSpacing.medium,
        children: [
          TRText(
            '${run.model} · ${context.l10n.agentsStepCount(run.steps)}${run.finishedAt == null ? "" : context.l10n.agentsDuration((run.finishedAt! - run.startedAt).toString())}',
          ),
          if (run.inputTokens + run.outputTokens > 0)
            TRText(
              context.l10n.agentsTokenUsage(
                (run.estimated ? context.l10n.agentsEstimatedTokens : context.l10n.agentsTokenLabel)
                    .toString(),
                (run.inputTokens).toString(),
                (run.outputTokens).toString(),
              ),
            ),
          TRText(run.task),
          if (_responder != null && run.active)
            TRButton(
              onPressed: () async {
                try {
                  await api.stopSubagent(run.id);
                } on ApiException catch (e) {
                  if (mounted) setState(() => _items.add(_ErrorItem(e.message)));
                }
              },
              child: Text(context.l10n.agentsStop),
            ),
          for (final step in run.activity)
            TRText('${step["tool"]} · ${jsonEncode(step["arguments"])}\n${step["output"] ?? ""}'),
          if (run.result?.isNotEmpty == true) TRText(run.result!),
        ],
      ),
    );
  }

  Widget _transcript(BuildContext context, bool grouped) {
    final children = <Widget>[];
    // Tools that only exist to ask the user are shown as their request card.
    final current = _items.reversed.takeWhile((i) => i is! _UserItem);
    final waiting = current.any((i) => i is _RequestItem && i.state is RequestPending);
    final batches = <String, List<_RunItem>>{};
    for (final child in _items.whereType<_RunItem>()) {
      (batches[child.run.batch] ??= []).add(child);
    }
    final replaced = <_Item>{};
    for (var i = 1; i < _items.length; i++) {
      final call = _items[i - 1];
      if (call is _ToolItem &&
          _items[i] is _RequestItem &&
          const {'ask_user', 'request_credential'}.contains(call.name) &&
          call.ok != false) {
        replaced.add(call);
      }
    }
    final items = _items
        .where((i) => i is! _ToolItem || !batches.containsKey(i.id))
        .where((i) => i is! _RunItem || batches[i.run.batch]!.first == i)
        .where((i) => i is! _AssistantItem || i.text.trim().isNotEmpty)
        .where((i) => !replaced.contains(i))
        .toList();
    if (!_running &&
        items.isNotEmpty &&
        (items.last is _UserItem ||
            items.last is _ThoughtItem ||
            (items.last is _SummaryItem && (items.last as _SummaryItem).checkpoint == null))) {
      items.add(_NoticeItem(context.l10n.chatEmptyAnswer));
    }
    final busyRow = current.any(
      (i) => i is _ToolItem && i.status == TRChatToolStatus.running || i is _RunItem && i.run.active,
    );
    final live = _running && _link == _Link.online && !waiting;
    final progress = live && !busyRow && items.lastOrNull is! _AssistantItem
        ? _DelayedReveal(
            delay: const Duration(milliseconds: 300),
            child: _Ticker(
              builder: (now) {
                final duration = elapsed(_activity, now, messages: context.l10n);
                final label = progressLabel(_activity, now, messages: context.l10n);
                return TRChatStatusRow(
                  label: duration.isEmpty ? label : '$label · $duration',
                  status: TRChatToolStatus.running,
                );
              },
            ),
          )
        : null;
    int? anchorIndex;
    var turn = -1;
    final answer = <String>[];
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item is _UserItem) {
        turn++;
        answer.clear();
      } else if (item is _AssistantItem) {
        answer.add(item.text);
      }
      final prev = i > 0 ? items[i - 1] : null;
      if (prev != null) children.add(SizedBox(height: _gap(prev, item)));
      if (identical(item, _anchor)) anchorIndex = children.length;
      if (item is _RunItem && batches[item.run.batch]!.length > 1) {
        children.add(_batchCard(batches[item.run.batch]!));
      } else if (grouped && item is _ToolItem && i + 1 < items.length && items[i + 1] is _ToolItem) {
        final steps = [item];
        while (i + 1 < items.length && items[i + 1] is _ToolItem) {
          steps.add(items[++i] as _ToolItem);
        }
        children.add(_Activity(steps: steps, onInspect: _inspectActivity, activity: _activity));
      } else {
        final next = i + 1 < items.length ? items[i + 1] : null;
        final endsTurn = next == null ? !_running : next is _UserItem;
        children.add(
          _buildItem(
            item,
            endsTurn: endsTurn,
            streaming: next == null && live,
            actions: endsTurn && turn >= 0 && item is _AssistantItem
                ? _actions(turn, answer.join('\n\n'), latest: i + 1 == items.length)
                : null,
          ),
        );
      }
      if (turn >= 0 &&
          (_responder != null || answer.isNotEmpty) &&
          item is! _AssistantItem &&
          (i + 1 == items.length ? !_running : items[i + 1] is _UserItem)) {
        children.add(
          TRChatResponse(footer: _actions(turn, answer.join('\n\n'), latest: i + 1 == items.length)),
        );
      }
    }
    // Before the first token, use the same response slot and gap as the answer.
    if (progress != null) {
      if (items.isNotEmpty) children.add(SizedBox(height: _gap(items.last, null)));
      children.add(TRChatResponse(footer: progress));
    }
    // A drag that starts on an activity button must not extend a selection
    // into unrelated messages. Keep each message and result selectable.
    final padding = const EdgeInsets.symmetric(vertical: TRSpacing.extraLarge)
        .add(EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)));
    final rows = <Widget>[
      for (final c in children)
        _centered(
          _hPad(
            c is _Activity || c is SizedBox
                ? c
                : SelectionArea(
                    onSelectionChanged: (selection) {
                      if (selection != null && selection.plainText.isNotEmpty) _following.value = false;
                    },
                    child: c,
                  ),
          ),
        ),
    ];
    final start = anchorIndex;
    return LayoutBuilder(
      builder: (context, constraints) {
        return ListView(
          controller: _scroll,
          padding: padding,
          children: start == null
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
                ],
        );
      },
    );
  }

  double _gap(_Item previous, _Item? next) {
    if (next is _UserItem) return TRSpacing.twoExtraLarge;
    if (previous is _UserItem) return TRSpacing.twoExtraLarge;
    if (previous is _RequestItem || next is _RequestItem) return TRSpacing.large;
    if (previous is _ToolItem && next is _ToolItem) return 0;
    return TRSpacing.small;
  }

  Widget _buildItem(_Item item, {required bool endsTurn, required bool streaming, Widget? actions}) =>
      switch (item) {
        _UserItem(:final text, :final files) => _userBubble(
          files.isEmpty
              ? Text(text)
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Wrap(
                      children: [for (final file in files) SentAttachment(api, file, key: ValueKey(file.id))],
                    ),
                    if (text.isNotEmpty) Text(text),
                  ],
                ),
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
            if (open) _inspectActivity();
            setState(() => summary.open = open);
          },
          details: TRText(summary.text),
        ),
        _AssistantItem(:final live) => ValueListenableBuilder<String>(
          key: ObjectKey(item),
          valueListenable: live,
          builder: (_, text, _) =>
              StreamingReply(text: text, streaming: streaming, complete: endsTurn, actions: actions),
        ),
        _ErrorItem(:final message) => TRAlert(
          variant: TRStatusVariant.danger,
          icon: const Icon(LucideIcons.circleAlert),
          title: Text(context.l10n.commonSomethingWentWrong),
          description: Text(context.l10n.serverError(message)),
        ),
        final _RunItem child => _runCard(child),
        final _ToolItem tool => _Activity(steps: [tool], onInspect: _inspectActivity, activity: _activity),
        final _RequestItem r when _responder == null => ResolvedRequest(request: r.request, state: r.state),
        final _RequestItem r => RequestCard(
          key: ValueKey(r.id),
          id: r.id,
          request: r.request,
          state: r.state,
          responder: _responder!,
        ),
        _AttachmentItem(:final file) => Align(
          alignment: AlignmentDirectional.centerStart,
          child: SentAttachment(api, file, key: ValueKey(file.id)),
        ),
        _ImageItem(:final bytes, :final ratio) => _Screenshot(bytes: bytes, ratio: ratio),
        _CommandItem(:final text) => TRText(context.l10n.serverError(text)),
        _NoticeItem(:final message) => TRChatStatusRow(
          label: message,
          status: TRChatToolStatus.denied,
          icon: LucideIcons.circleStop,
        ),
      };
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

/// Boot uses only public labels. Never mount a live composer or open a
/// socket until the stored session has been checked.
class ChatBootLoading extends StatelessWidget {
  const ChatBootLoading({required this.conversation, super.key});
  final bool conversation;

  @override
  Widget build(BuildContext context) => LoadingRegion(
    child: Column(
      children: [
        TRPaneHeader(
          leading: HomeShell.menuButton,
          divider: false,
          title: conversation ? const LoadingLine(.38) : Text(context.l10n.chatNewConversation),
        ),
        Expanded(
          child: conversation
              ? const _DelayedReveal(delay: Duration(milliseconds: 150), child: TranscriptLoading())
              : _EmptyState(onPick: (_) {}, loading: true),
        ),
        _centered(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              TRSpacing.large,
              TRSpacing.small,
              TRSpacing.large,
              TRSpacing.large,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LoadingSlot(
                  TRButton(
                    appearance: TRAppearance.ghost,
                    leading: const Icon(LucideIcons.cpu),
                    onPressed: null,
                    child: Text(context.l10n.modelChat),
                  ),
                ),
                const LoadingField(lines: 3),
              ],
            ),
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
  const TranscriptLoading({super.key});

  @override
  Widget build(BuildContext context) => LoadingRegion(
    child: ListView(
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.extraLarge),
      children: [
        for (final width in const [.65, .42]) ...[
          _centered(
            _hPad(_userBubble(FractionallySizedBox(widthFactor: width, child: const LoadingLine(1)))),
          ),
          const SizedBox(height: TRSpacing.twoExtraLarge),
          _centered(
            _hPad(Column(children: [const LoadingLine(.94), const LoadingLine(.86), LoadingLine(width)])),
          ),
          const SizedBox(height: TRSpacing.twoExtraLarge),
        ],
      ],
    ),
  );
}

Widget _hPad(Widget child) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: TRSpacing.extraLarge),
  child: child,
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

/// Only adjacent calls share a line. Requests, answers and screenshots
/// stay in transcript order and are never hidden inside a disclosure.
class _Activity extends StatefulWidget {
  const _Activity({required this.steps, required this.onInspect, required this.activity});
  final TurnActivity? activity;
  final VoidCallback onInspect;
  final List<_ToolItem> steps;

  @override
  State<_Activity> createState() => _ActivityState();
}

class _ActivityState extends State<_Activity> {
  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    final active = steps.where((s) => s.status == TRChatToolStatus.running).firstOrNull;
    if (active == null) return _rows('');
    return _Ticker(builder: (now) => _rows(elapsed(widget.activity, now, messages: context.l10n)));
  }

  Widget _rows(String duration) {
    final steps = widget.steps;
    final first = steps.first;
    Widget call(_ToolItem step) => _ToolCall(
      item: step,
      duration: duration,

      onChanged: (open) => setState(() {
        if (open) widget.onInspect();
        if (steps.length > 1) first.groupOpen = true;
        step.detailsOpen = open;
      }),
    );
    if (steps.length == 1) return call(first);

    final active = steps.where((s) => s.status == TRChatToolStatus.running).firstOrNull;
    final failed = steps.where((s) => s.status == TRChatToolStatus.failed).length;
    final cancelled = steps.where((s) => s.cancelled).length;
    final denied = steps.where((s) => s.status == TRChatToolStatus.denied && !s.cancelled).length;
    final issues = [
      if (failed > 0) context.l10n.chatFailedCount(failed.toString()),
      if (denied > 0) context.l10n.chatDeniedCount(denied.toString()),
      if (cancelled > 0) context.l10n.chatCancelledCount(cancelled.toString()),
    ];
    final status = active != null
        ? TRChatToolStatus.running
        : failed > 0
        ? TRChatToolStatus.failed
        : issues.isNotEmpty
        ? TRChatToolStatus.denied
        : TRChatToolStatus.succeeded;
    final count = context.l10n.chatActionCount(steps.length.toString());
    final succeeded = steps.where((s) => s.status == TRChatToolStatus.succeeded);
    final last = succeeded.lastOrNull;
    String title(_ToolItem s) => describeAction(s.name, s.arguments, messages: context.l10n).label;
    final current = active ?? steps.last;
    final history = [
      if (issues.isNotEmpty) ...issues,
      if (active != null && last != null) '✓ ${title(last)}',
    ];
    return TRChatToolDisclosure(
      compact: true,
      icon: LucideIcons.layers,
      label: active == null
          ? '$count · ${title(current)}'
          : '${succeeded.length}/${steps.length} · ${title(current)}',
      secondaryLabel: history.isEmpty ? null : '· ${history.join(' · ')}',
      status: status,
      statusLabel: active != null
          ? context.l10n.chatRunning
          : issues.isEmpty
          ? context.l10n.chatDone
          : context.l10n.chatIncomplete,
      open: first.groupOpen ?? first.detailsOpen,
      onOpenChange: (open) {
        if (open) widget.onInspect();
        setState(() => first.groupOpen = open);
      },
      details: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: steps.map(call).toList()),
    );
  }
}

class _ToolCall extends StatelessWidget {
  const _ToolCall({required this.item, required this.onChanged, required this.duration});
  final String duration;

  final ValueChanged<bool> onChanged;

  final _ToolItem item;

  @override
  Widget build(BuildContext context) {
    final d = describeAction(item.name, item.arguments, messages: context.l10n);
    final status = item.status;
    return TRChatToolDisclosure(
      compact: true,
      compactSuccess: true,
      open: item.detailsOpen,
      onOpenChange: onChanged,
      icon: d.icon,
      label: d.label,
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => duration.isEmpty ? context.l10n.chatRunning : duration,
        TRChatToolStatus.failed => context.l10n.chatFailed,
        TRChatToolStatus.denied => item.cancelled ? context.l10n.chatCancelled : context.l10n.chatNotAllowed,
        _ => context.l10n.chatDone,
      },
      details: SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            TRText(item.name),
            CodeBlock(
              text: const JsonEncoder.withIndent('  ').convert(detailArguments(item.name, item.arguments)),
              language: 'json',
            ),
            if (item.output != null) CodeBlock(text: item.output!.trimRight(), wrap: true),
          ],
        ),
      ),
    );
  }
}

enum _LocationAction { general, add }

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
      if (choice == _LocationAction.add) {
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
      uiSize: TRUiDensityScope.resolveSize(context, null) == TRUiSize.xl ? TRUiSize.lg : TRUiSize.md,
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
  const _EmptyState({required this.onPick, this.project, this.loading = false});
  final bool loading;

  final ValueChanged<String> onPick;
  final Project? project;

  List<(IconData, String, String)> _suggestions(AppLocalizations l) => [
    (LucideIcons.server, l.chatListEnvironments, l.chatWhatEnvironmentsCanYouUseRightNow),
    (LucideIcons.squareTerminal, l.chatCheckSystem, l.chatCheckTheOSAndInstalledToolsIn),
    (LucideIcons.fileCode, l.chatWriteAScript, l.chatWriteAPythonScriptThatPrintsThe),
  ];

  List<(IconData, String, String)> _projectSuggestions(AppLocalizations l) => [
    (LucideIcons.bookOpenText, l.chatGetOriented, l.chatSummarizeThisProjectAndItsInstructions),
    (LucideIcons.folderTree, l.chatExploreFiles, l.chatShowMeHowThisProjectIsOrganized),
    (LucideIcons.gitBranch, l.chatReviewChanges, l.chatWhatChangedRecentlyInThisProject),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final project = this.project;
    final suggestions = project == null ? _suggestions(context.l10n) : _projectSuggestions(context.l10n);
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.all(TRSpacing.large),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: constraints.maxHeight - const EdgeInsets.all(TRSpacing.large).vertical,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: TRMeasurements.readingWidth),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: TRSpacing.large,
                children: [
                  Icon(LucideIcons.sparkles, color: colors.primaryForeground, size: TRSpacing.extraLarge),
                  TRText(
                    context.l10n.chatHowCanIHelp,
                    variant: TRTextVariant.headingLg,
                    align: TRTextAlign.center,
                  ),
                  if (project != null)
                    TRText(
                      context.l10n.chatProjectScope(project.name.toString()),
                      color: TRTextColor.muted,
                      align: TRTextAlign.center,
                    ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: TRSpacing.small,
                    runSpacing: TRSpacing.small,
                    children: [
                      for (final (icon, label, prompt) in suggestions)
                        if (loading)
                          LoadingSlot(
                            TRButton(
                              appearance: TRAppearance.outline,
                              multiline: true,
                              leading: Icon(icon),
                              onPressed: null,
                              child: Text(label),
                            ),
                          )
                        else
                          TRButton(
                            appearance: TRAppearance.outline,
                            multiline: true,
                            leading: Icon(icon),
                            onPressed: () => onPick(prompt),
                            child: Text(label),
                          ),
                    ],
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
