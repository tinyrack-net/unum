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
import '../pages/home_shell.dart';
import '../router.dart';
import '../pages/settings_page.dart' show SettingsCategory;
import '../session.dart';
import '../widgets.dart' show pageMaxWidth, secondaryActionSize;
import '../loading.dart';
import 'activity.dart';
import 'commands.dart';

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey, KeyEvent;

import 'chat_markdown.dart';
import 'streaming_reply.dart';
import 'request_card.dart';
import 'model_picker.dart';

sealed class _Item {}

class _UserItem extends _Item {
  _UserItem(this.text);
  final String text;
}

class _AssistantItem extends _Item {
  _AssistantItem(this.text);
  String text;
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

class _ImageItem extends _Item {
  _ImageItem(String data) : bytes = base64Decode(data);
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

class _ChatPageState extends State<ChatPage> implements RequestResponder {
  ChatConnection? _conn;
  StreamSubscription<CoreEvent>? _sub;
  final _items = <_Item>[];
  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  late final _scroll = _TranscriptController(() => _followBottom);
  bool _running = false;
  TurnActivity? _activity;
  bool _loading = false;
  bool _followBottom = true;
  _Link _link = _Link.connecting;
  Timer? _retry;

  /// The conversation the socket follows. Differs from the route right after
  /// the first message of a new chat, until the router catches up.
  String? _open;
  ModelSelection _selection = const ModelSelection.server();
  ModelSelection? _pendingModel;
  String? _defaultModel;
  bool _needsModel = false;

  Future<void> _loadDefaultModel() async {
    try {
      final data = await widget.session.api.providers();
      if (mounted) {
        setState(() {
          _needsModel = data.providers.isEmpty;
          _defaultModel = data.providers.where((p) => p.id == data.defaultId).firstOrNull?.model;
        });
      }
    } on ApiException catch (e) {
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    }
  }

  ContextUsage? _usage;
  int _selected = 0;
  bool _dismissed = false;
  bool _lastSlash = false;
  List<ChatCommand> get _choices => _dismissed || _running ? const [] : suggestions(_input.text);
  KeyEventResult _commandKey(FocusNode node, KeyEvent event) {
    final choices = _choices;
    if (event is! KeyDownEvent || choices.isEmpty || !_input.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      setState(() => _dismissed = true);
    } else if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      setState(
        () => _selected = (_selected + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)) % choices.length,
      );
    } else if (key == LogicalKeyboardKey.tab) {
      _pickSuggestion('${choices[_selected].label} ');
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  void initState() {
    super.initState();
    _loadDefaultModel();
    _input.addListener(() {
      if (_input.text.startsWith('/') || _lastSlash) {
        setState(() {
          _lastSlash = _input.text.startsWith('/');
          if (_lastSlash) {
            _selected = 0;
            _dismissed = false;
          }
        });
      }
    });
    _scroll.addListener(_onScroll);
    _open = widget.conversationId;
    _loading = _open != null;
    _connect();
  }

  @override
  void didUpdateWidget(ChatPage old) {
    super.didUpdateWidget(old);
    final id = widget.conversationId;
    if (id != _open || (id == null && widget.projectId != old.projectId)) {
      _pendingModel = null;
      _selection = const ModelSelection.server();
      _switchTo(id);
    }
  }

  @override
  void dispose() {
    _retry?.cancel();
    _sub?.cancel();
    _conn?.close();
    _input.dispose();
    _inputFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    _retry?.cancel();
    await _sub?.cancel();
    await _conn?.close();
    if (!mounted) return;
    final conn = ChatConnection(widget.session.config!);
    _conn = conn;
    setState(() => _link = _Link.connecting);
    _sub = conn.events.listen(_onEvent);
    try {
      await conn.connect();
      if (!mounted || !identical(conn, _conn)) return;
      setState(() => _link = _Link.online);
      // Reconnecting refreshes the same conversation. Keep its transcript
      // and scroll position until the new snapshot arrives.
      conn.open(_open, project: _open == null ? widget.projectId : null);
    } catch (_) {
      _lost();
    }
  }

  /// A reconnect reopens the conversation, which also picks up a turn that
  /// kept running on the server.
  void _lost() {
    if (!mounted) return;
    setState(() => _link = _Link.offline);
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 3), _connect);
  }

  /// Follows [id] on the socket. Focus is left alone: re-requesting it while
  /// the user is already typing restarts the text input connection on the web
  /// and drops the keystroke in flight.
  void _switchTo(String? id) {
    _open = id;
    setState(() {
      _items.clear();
      _expandedBatches.clear();
      _activity = null;
      _running = false;
      _loading = id != null;
      _followBottom = true;
    });
    if (_link == _Link.online) _conn?.open(id, project: id == null ? widget.projectId : null);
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
    final atBottom = pos.extentAfter < 48;
    final byUser = pos.userScrollDirection != ScrollDirection.idle;
    if (atBottom && !_followBottom) {
      setState(() => _followBottom = true);
    } else if (!atBottom && _followBottom && byUser) {
      setState(() => _followBottom = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_followBottom) return;
      final pos = _scroll.position;
      if (pos.extentAfter > 0) {
        _scroll.animateTo(pos.maxScrollExtent, duration: TRMotion.normal, curve: TRMotion.standard);
      }
    });
  }

  static _Item _fromTranscript(TranscriptItem i) => switch (i) {
    UserItem(:final text) => _UserItem(text),
    CompactItem(:final checkpoint) => _SummaryItem.compacted(checkpoint),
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
    ImageItem(:final data) => _ImageItem(data),
  };

  void _onEvent(CoreEvent e) {
    if (e is CoreError && e.message == ChatConnection.disconnected) {
      _lost();
      return;
    }
    setState(() {
      switch (e) {
        case Opened(:final id, :final items, :final running):
          // Replies to an older `open` are dropped.
          if (id != _open) return;
          _selection = _pendingModel ?? ModelSelection.restore(items);
          _items
            ..clear()
            ..addAll(items.map(_fromTranscript));
          _usage = null;
          _running = running;
          _activity = e.activity;
          _loading = false;
        case ContextUsage():
          _usage = e;
        case Compacted(:final checkpoint):
          _items.add(_SummaryItem.compacted(checkpoint));
        case CommandResult(:final text):
          if (_activity == null) _running = false;
          _items.add(_CommandItem(text));
        case Created(:final conversation):
          _open = conversation.id;
          widget.session.addConversation(conversation);
          // Give the new chat its address without rebuilding the page.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && widget.conversationId == null) context.go(Routes.conversation(conversation.id));
          });
        case TurnActivity():
          if (!_running || _activity == null) _pendingModel = null;
          _activity = e;
          _running = true;
        case SummaryDelta(:final id, :final text):
          final last = _items.lastOrNull;
          if (last is _SummaryItem && last.id == id) {
            last.text += text;
          } else {
            _items.add(_SummaryItem(id, text));
          }
        case AssistantStart():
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
        case ImageEvent(:final data):
          _items.add(_ImageItem(data));
        case RequestUpdated(:final id, :final state):
          for (final item in _items.whereType<_RequestItem>()) {
            if (item.id == id) item.state = state;
          }
        case TurnDone(:final stopped):
          _activity = null;
          _running = false;
          _items.removeWhere((i) => i is _AssistantItem && i.text.trim().isEmpty);
          if (stopped) _items.add(_NoticeItem(context.l10n.chatStopped));
          final id = _open;
          if (id != null) widget.session.touchConversation(id);
        case CoreError(:final message):
          if (_activity == null) _running = false;
          _items.add(_ErrorItem(message));
          _loading = false;
      }
    });
  }

  Future<void> _chooseModel() async {
    final id = _open;
    final result = await showTRDialog<ModelSelection>(
      context: context,
      builder: (_) => ChatModelPicker(session: widget.session, selection: _selection),
    );
    if (mounted && result != null && id == _open) {
      setState(() {
        _selection = result;
        _usage = null;
        _pendingModel = result;
      });
      if (result.provider == null) await _loadDefaultModel();
    }
  }

  void _send(String text) {
    if (_loading || _running || _link != _Link.online) return;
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
        _followBottom = true;
      });
      _conn?.execute(command, args, _selection);
      _scrollToBottom();
      return;
    }
    if (text.startsWith('//')) text = text.substring(1);
    setState(() {
      _items.add(_UserItem(text));
      _activity = null;
      _running = true;
      _followBottom = true;
    });
    _conn?.send(text, selection: _selection);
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
  Widget build(BuildContext context) {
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(
          leading: HomeShell.menuButton,
          // Keep the jump action out of the transcript. Its slot is stable
          // even when long titles truncate or the user scrolls away.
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
              if (_usage case final usage?)
                TRButton(
                  appearance: TRAppearance.ghost,
                  uiSize: secondaryActionSize(context),
                  onPressed: _running ? null : () => _send('/context'),
                  child: Text(context.l10n.chatContextUsage((usage.percent).toString())),
                ),
              if (_link == _Link.offline) Flexible(child: _LinkBadge(link: _link)),
              Visibility(
                visible: !_followBottom && !empty && !_loading,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: TRIconButton(
                  appearance: TRAppearance.ghost,
                  uiSize: secondaryActionSize(context),
                  label: context.l10n.chatScrollToLatest,
                  icon: const Icon(LucideIcons.arrowDownToLine),
                  onPressed: () {
                    setState(() => _followBottom = true);
                    _scrollToBottom();
                  },
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loading && _link == _Link.offline
              ? Center(
                  child: TRButton(onPressed: _connect, child: Text(context.l10n.routerRetry)),
                )
              : _loading
              ? const TranscriptLoading()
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
                              onPressed: () => context.go(Routes.settingsCategory(SettingsCategory.model)),
                              child: Text(context.l10n.setupModel),
                            ),
                          ],
                        ),
                      )
                    : _EmptyState(onPick: _pickSuggestion, project: project)
              : _transcript(),
        ),
        if (!_needsModel)
          _centered(
            Padding(
              padding: const EdgeInsets.fromLTRB(
                TRSpacing.large,
                TRSpacing.small,
                TRSpacing.large,
                TRSpacing.large,
              ),
              child: Focus(
                canRequestFocus: false,
                onKeyEvent: _commandKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, c) in _choices.indexed)
                      TRButton(
                        appearance: i == _selected ? TRAppearance.outline : TRAppearance.ghost,
                        onPressed: () {
                          _input.clear();
                          _send(c.label);
                          _inputFocus.requestFocus();
                        },
                        child: Text('${c.label} · ${c.description}'),
                      ),
                    TRChatComposer(
                      sendLabel: context.l10n.requestSend,
                      stopLabel: context.l10n.chatStop,
                      controller: _input,
                      focusNode: _inputFocus,
                      enabled: !secureEntry,
                      running: _running,
                      onStop: _stop,
                      // The draft stays editable while the socket reconnects.
                      sendEnabled: _link == _Link.online && !_loading,
                      placeholder: secureEntry
                          ? (_items.whereType<_RequestItem>().any(
                                  (i) => i.state is RequestPending && i.request is BrowserHelpRequest,
                                )
                                ? context.l10n.chatOpenTheBrowserAbove
                                : context.l10n.chatUseTheSecureFormAbove)
                          : context.l10n.chatMessageUnum,
                      toolbar: TRButton(
                        appearance: TRAppearance.ghost,
                        uiSize: secondaryActionSize(context),
                        leading: const Icon(LucideIcons.cpu),
                        onPressed: _running || _loading || secureEntry ? null : _chooseModel,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: TRSpacing.extraSmall,
                          children: [
                            Flexible(
                              child: Text(
                                _selection.model ?? _defaultModel ?? context.l10n.modelChat,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const Icon(LucideIcons.chevronDown),
                          ],
                        ),
                      ),
                      scope: project == null ? null : '${project.name} · ${project.env}:${project.path}',
                      scopeIcon: project == null ? null : LucideIcons.folder,
                      onSend: (text) {
                        final matches = suggestions(text);
                        _send(
                          matches.isEmpty || _dismissed ? text : matches[_selected % matches.length].label,
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  void _pickSuggestion(String text) {
    _input.text = text;
    _input.selection = TextSelection.collapsed(offset: text.length);
    _inputFocus.requestFocus();
  }

  void _inspectActivity() {
    // Opening details is a reading action, not new output. Don't jump past
    // the command to the bottom of its result.
    if (!_followBottom) return;
    setState(() => _followBottom = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients && _scroll.position.extentAfter <= 1) {
        setState(() => _followBottom = true);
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
          if (pending > 0)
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
          if (run.active)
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

  Widget _transcript() {
    final children = <Widget>[];
    // Tools that only exist to ask the user are shown as their request card.
    final current = _items.reversed.takeWhile((i) => i is! _UserItem);
    final waiting = current.any((i) => i is _RequestItem && i.state is RequestPending);
    final batches = <String, List<_RunItem>>{};
    for (final child in _items.whereType<_RunItem>()) {
      (batches[child.run.batch] ??= []).add(child);
    }
    final items = _items
        .where((i) => i is! _ToolItem || !batches.containsKey(i.id))
        .where((i) => i is! _RunItem || batches[i.run.batch]!.first == i)
        .where((i) => i is! _AssistantItem || i.text.trim().isNotEmpty)
        .where((i) => !(i is _ToolItem && const {'ask_user', 'request_credential'}.contains(i.name)))
        .toList();
    final executing = items.lastOrNull is _ToolItem && (items.last as _ToolItem).ok == null;
    final progress = _running && _link == _Link.online && !waiting && !executing
        ? _Ticker(
            builder: (now) {
              final duration = elapsed(_activity, now, messages: context.l10n);
              final label = progressLabel(_activity, now, messages: context.l10n);
              return TRChatStatusRow(
                label: duration.isEmpty ? label : '$label · $duration',
                status: TRChatToolStatus.running,
              );
            },
          )
        : null;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final prev = i > 0 ? items[i - 1] : null;
      if (prev != null) children.add(SizedBox(height: _gap(prev, item)));
      if (item is _RunItem && batches[item.run.batch]!.length > 1) {
        children.add(_batchCard(batches[item.run.batch]!));
        continue;
      }
      if (item is _ToolItem && i + 1 < items.length && items[i + 1] is _ToolItem) {
        final steps = [item];
        while (i + 1 < items.length && items[i + 1] is _ToolItem) {
          steps.add(items[++i] as _ToolItem);
        }
        children.add(_Activity(steps: steps, onInspect: _inspectActivity, activity: _activity));
        continue;
      }
      final next = i + 1 < items.length ? items[i + 1] : null;
      final endsTurn = next == null ? !_running : next is _UserItem;
      children.add(_buildItem(item, endsTurn: endsTurn, progress: next == null ? progress : null));
    }
    // Before the first token, use the same response slot and gap as the answer.
    if (progress != null && items.lastOrNull is! _AssistantItem) {
      if (items.isNotEmpty) children.add(SizedBox(height: _gap(items.last, null)));
      children.add(TRChatResponse(footer: progress));
    }
    // A drag that starts on an activity button must not extend a selection
    // into unrelated messages. Keep each message and result selectable.
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.extraLarge),
      children: [
        for (final c in children)
          _centered(_hPad(c is _Activity || c is SizedBox ? c : SelectionArea(child: c))),
      ],
    );
  }

  double _gap(_Item previous, _Item? next) {
    if (next is _UserItem) return TRSpacing.twoExtraLarge;
    if (previous is _UserItem) return TRSpacing.extraLarge;
    if (previous is _RequestItem || next is _RequestItem) return TRSpacing.large;
    return TRSpacing.medium;
  }

  Widget _buildItem(_Item item, {required bool endsTurn, Widget? progress}) => switch (item) {
    _UserItem(:final text) => _userBubble(TRText(text)),
    final _SummaryItem summary => TRChatToolDisclosure(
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
    _AssistantItem(:final text) => StreamingReply(
      key: ObjectKey(item),
      text: text,
      streaming: progress != null,
      complete: endsTurn,
      progress: progress,
    ),
    _ErrorItem(:final message) => TRAlert(
      variant: TRStatusVariant.danger,
      icon: const Icon(LucideIcons.circleAlert),
      title: Text(context.l10n.commonSomethingWentWrong),
      description: Text(context.l10n.serverError(message)),
    ),
    final _RunItem child => _runCard(child),
    final _ToolItem tool => _Activity(steps: [tool], onInspect: _inspectActivity, activity: _activity),
    final _RequestItem r => RequestCard(
      key: ValueKey(r.id),
      id: r.id,
      request: r.request,
      state: r.state,
      responder: this,
    ),
    _ImageItem(:final bytes) => _Screenshot(bytes: bytes),
    _CommandItem(:final text) => TRText(context.l10n.commandResult(text)),
    _NoticeItem(:final message) => TRChatStatusRow(
      label: message,
      status: TRChatToolStatus.denied,
      icon: LucideIcons.circleStop,
    ),
  };
}

/// Centers a column of at most [pageMaxWidth] and makes [child] fill it,
/// so content inside starts at the column's left edge instead of being
/// shrink-wrapped and centered.
Widget _centered(Widget child) => Center(
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: pageMaxWidth + TRSpacing.large * 2),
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
          title: conversation ? const LoadingLine(.38) : Text(context.l10n.chatNewConversation),
        ),
        Expanded(
          child: conversation ? const TranscriptLoading() : _EmptyState(onPick: (_) {}, loading: true),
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
                    uiSize: secondaryActionSize(context),
                    leading: const Icon(LucideIcons.cpu),
                    onPressed: null,
                    child: Text(context.l10n.environmentsServerDefault),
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
          const SizedBox(height: TRSpacing.extraLarge),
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
  padding: const EdgeInsets.symmetric(horizontal: TRSpacing.large),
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
      compactSuccess: steps.length > 1,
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
    final names = steps.map((step) => step.name).toSet();
    final topic = names.every((n) => n.startsWith('browser_'))
        ? context.l10n.chatWebBrowsing
        : names.every((n) => n.startsWith('env_'))
        ? context.l10n.settingsWorkspace
        : names.any((n) => n.startsWith('app_')) &&
              names.every(
                (n) => const {'app_save', 'app_list', 'dry_run', 'runtime_run', 'skill_read'}.contains(n),
              )
        ? context.l10n.commonApp
        : context.l10n.chatActivity;
    // Keep the trailing status short even on narrow phones.
    final summary = issues.length > 1 ? '$count · ${issues.join(' · ')}' : count;
    return TRChatToolDisclosure(
      icon: LucideIcons.layers,
      label: active == null
          ? topic
          : describeAction(active.name, active.arguments, messages: context.l10n).label,
      secondaryLabel: '· $summary',
      status: status,
      statusLabel: active != null
          ? (duration.isEmpty ? context.l10n.chatRunning : duration)
          : issues.isEmpty
          ? context.l10n.chatDone
          : issues.length == 1
          ? issues.single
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
  const _ToolCall({
    required this.item,
    required this.onChanged,
    required this.compactSuccess,
    required this.duration,
  });
  final String duration;
  final bool compactSuccess;
  final ValueChanged<bool> onChanged;

  final _ToolItem item;

  @override
  Widget build(BuildContext context) {
    final d = describeAction(item.name, item.arguments, messages: context.l10n);
    final status = item.status;
    return TRChatToolDisclosure(
      compactSuccess: compactSuccess,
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

class _LinkBadge extends StatelessWidget {
  const _LinkBadge({required this.link});

  final _Link link;

  @override
  Widget build(BuildContext context) {
    final offline = link == _Link.offline;
    return TRBadge(
      variant: offline ? TRStatusVariant.danger : TRStatusVariant.warning,
      child: Text(
        offline ? context.l10n.chatOfflineReconnecting : context.l10n.chatConnecting,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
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
          constraints: BoxConstraints(minHeight: constraints.maxHeight - TRSpacing.large * 2),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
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
                              leading: Icon(icon),
                              onPressed: null,
                              child: Text(label),
                            ),
                          )
                        else
                          TRButton(
                            appearance: TRAppearance.outline,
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
  const _Screenshot({required this.bytes});

  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    final theme = context.tinyrackTheme;
    final image = Image.memory(bytes, gaplessPlayback: true, filterQuality: FilterQuality.medium);
    return Semantics(
      button: true,
      label: context.l10n.chatBrowserScreenshot,
      child: GestureDetector(
        onTap: () => showTRDialog<void>(
          context: context,
          builder: (_) => TRDialog(
            title: Text(context.l10n.chatBrowserScreenshot),
            content: InteractiveViewer(maxScale: 4, child: image),
          ),
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                border: Border.all(color: theme.border),
                borderRadius: const BorderRadius.all(TRRadii.large),
              ),
              child: ClipRRect(borderRadius: const BorderRadius.all(TRRadii.large), child: image),
            ),
          ),
        ),
      ),
    );
  }
}
