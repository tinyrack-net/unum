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
import '../session.dart';
import 'chat_markdown.dart';
import 'request_card.dart';

/// Reading width of the transcript. Wider lines are hard to read.
const double _maxContentWidth = 760;

sealed class _Item {}

class _UserItem extends _Item {
  _UserItem(this.text);
  final String text;
}

class _AssistantItem extends _Item {
  _AssistantItem(this.text);
  String text;
}

class _ToolItem extends _Item {
  _ToolItem(this.id, this.name, this.arguments, {this.ok, this.output});
  final String id;
  final String name;
  final Object? arguments;
  bool? ok;
  String? output;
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

class _NoticeItem extends _Item {
  _NoticeItem(this.message);
  final String message;
}

enum _Link { connecting, online, offline }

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
  final _scroll = ScrollController();
  bool _running = false;
  bool _loading = false;
  bool _followBottom = true;
  _Link _link = _Link.connecting;
  Timer? _retry;

  /// The conversation the socket follows. Differs from the route right after
  /// the first message of a new chat, until the router catches up.
  String? _open;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _open = widget.conversationId;
    _connect();
  }

  @override
  void didUpdateWidget(ChatPage old) {
    super.didUpdateWidget(old);
    final id = widget.conversationId;
    if (id != _open || (id == null && widget.projectId != old.projectId)) _switchTo(id);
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
    final conn = ChatConnection(widget.session.config!);
    _conn = conn;
    setState(() => _link = _Link.connecting);
    _sub = conn.events.listen(_onEvent);
    try {
      await conn.connect();
      if (!mounted || !identical(conn, _conn)) return;
      setState(() => _link = _Link.online);
      _switchTo(_open);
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

  /// Following stops only when the user scrolls away. Content growing under
  /// an animation that aims at an old bottom (events that arrive within one
  /// frame, a card that lays out taller) must not count as scrolling away.
  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final atBottom = pos.maxScrollExtent - pos.pixels < 48;
    final byUser = pos.userScrollDirection != ScrollDirection.idle;
    if (atBottom && !_followBottom) {
      setState(() => _followBottom = true);
    } else if (!atBottom && _followBottom && byUser) {
      setState(() => _followBottom = false);
    }
  }

  void _scrollToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients || !mounted) return;
      final target = _scroll.position.maxScrollExtent;
      if (animate) {
        _scroll.animateTo(target, duration: TRMotion.normal, curve: TRMotion.standard);
      } else {
        _scroll.jumpTo(target);
      }
    });
  }

  /// The list changed size without scrolling: content grew (a reply, a card
  /// laying out), the window was resized, or the list was rebuilt for
  /// another layout and attached at the top. A following view stays at the
  /// newest message.
  bool _onMetrics(ScrollMetricsNotification n) {
    if (_followBottom && n.metrics.extentAfter > 1 && _scroll.hasClients) {
      final pos = _scroll.position;
      if (pos.userScrollDirection == ScrollDirection.idle && !pos.isScrollingNotifier.value) {
        _scrollToBottom(animate: false);
      }
    }
    return false;
  }

  static _Item _fromTranscript(TranscriptItem i) => switch (i) {
    UserItem(:final text) => _UserItem(text),
    AssistantItem(:final text) => _AssistantItem(text),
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
    var jump = false;
    setState(() {
      switch (e) {
        case Opened(:final id, :final items, :final running):
          // Replies to an older `open` are dropped.
          if (id != _open) return;
          _items
            ..clear()
            ..addAll(items.map(_fromTranscript));
          _running = running;
          _loading = false;
          jump = true;
        case Created(:final conversation):
          _open = conversation.id;
          widget.session.addConversation(conversation);
          // Give the new chat its address without rebuilding the page.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && widget.conversationId == null) context.go(Routes.conversation(conversation.id));
          });
        case AssistantStart():
          _items.add(_AssistantItem(''));
        case AssistantDelta(:final text):
          final last = _items.lastOrNull;
          if (last is _AssistantItem) {
            last.text += text;
          } else {
            _items.add(_AssistantItem(text));
          }
        case ToolCallEvent(:final id, :final name, :final arguments):
          _items.add(_ToolItem(id, name, arguments));
        case ToolResultEvent(:final id, :final ok, :final output):
          for (final item in _items.whereType<_ToolItem>()) {
            if (item.id == id) {
              item.ok = ok;
              item.output = output;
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
          _running = false;
          _items.removeWhere((i) => i is _AssistantItem && i.text.trim().isEmpty);
          if (stopped) _items.add(_NoticeItem('Stopped'));
          final id = _open;
          if (id != null) widget.session.touchConversation(id);
        case CoreError(:final message):
          _items.add(_ErrorItem(message));
          _loading = false;
      }
    });
    if (jump) {
      _scrollToBottom(animate: false);
    } else if (_followBottom) {
      _scrollToBottom();
    }
  }

  void _send(String text) {
    if (_running || _link != _Link.online) return;
    setState(() {
      _items.add(_UserItem(text));
      _running = true;
      _followBottom = true;
    });
    _conn?.send(text);
    _scrollToBottom();
  }

  void _stop() => _conn?.stop();

  // RequestResponder: answers go out on the socket; the server's
  // request_updated event updates the card on every device.
  @override
  void approve(String request) => _conn?.approve(request);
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
  CoreApi get api => widget.session.api;
  @override
  void submitForm(String request, Map<String, Object?> values) => _conn?.submitForm(request, values);
  @override
  void linkDone(String request) => _conn?.linkDone(request);
  @override
  void submitCredential(String request, Map<String, String> fields) =>
      _conn?.submitCredential(request, fields);

  @override
  Widget build(BuildContext context) {
    final empty = _items.isEmpty && !_loading;
    final title = widget.session.conversations?.where((c) => c.id == _open).firstOrNull?.title;
    final project = _project;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(
          leading: HomeShell.menuButton,
          title: Text(title ?? 'New chat', maxLines: 1, overflow: TextOverflow.ellipsis),
          // A project chat says where it works.
          description: project == null
              ? null
              : Text(
                  '${project.name} · ${project.env}:${project.path}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
          // Only a lost connection is worth a badge; the first connect takes
          // milliseconds and a badge flashing in would shift the header.
          actions: [if (_link == _Link.offline) _LinkBadge(link: _link)],
        ),
        Expanded(
          child: Stack(
            children: [
              if (_loading)
                const Center(child: TRSpinner())
              else if (empty)
                _EmptyState(onPick: _pickSuggestion, project: project)
              else
                _transcript(),
              if (!_followBottom && !empty)
                Positioned(
                  bottom: TRSpacing.medium,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: TRIconButton(
                      appearance: TRAppearance.outline,
                      label: 'Scroll to latest',
                      icon: const Icon(LucideIcons.arrowDown),
                      onPressed: () {
                        setState(() => _followBottom = true);
                        _scrollToBottom();
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
        _centered(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              TRSpacing.large,
              TRSpacing.small,
              TRSpacing.large,
              TRSpacing.large,
            ),
            child: TRChatComposer(
              controller: _input,
              focusNode: _inputFocus,
              running: _running,
              onStop: _stop,
              // The draft stays editable while the socket reconnects.
              sendEnabled: _link == _Link.online,
              placeholder: 'Message AGENT',
              // The keyboard hint costs a line the transcript needs on
              // narrow screens and means nothing without a hardware keyboard.
              hint:
                  trChatComposerEnterSends(Theme.of(context).platform) &&
                      MediaQuery.sizeOf(context).width >= 600
                  ? 'Enter to send, Shift+Enter for a new line'
                  : null,
              onSend: _send,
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

  Widget _transcript() {
    final children = <Widget>[];
    // Tools that only exist to ask the user are shown as their request card.
    final items = _items
        .where((i) => !(i is _ToolItem && const {'ask_user', 'request_credential'}.contains(i.name)))
        .toList();
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final prev = i > 0 ? items[i - 1] : null;
      // Space between turns is larger than space inside a turn.
      final gap = prev == null
          ? 0.0
          : (item is _UserItem || prev is _UserItem)
          ? TRSpacing.extraLarge
          : (item is _ToolItem && prev is _ToolItem)
          ? TRSpacing.extraSmall
          : TRSpacing.medium;
      children.add(SizedBox(height: gap));
      // Copy sits under the last assistant message of a turn only, so a turn
      // with interleaved tool calls does not show a copy button per step.
      final next = i + 1 < items.length ? items[i + 1] : null;
      final endsTurn = next == null ? !_running : next is _UserItem;
      children.add(
        item is _AssistantItem ? _AssistantMessage(text: item.text, showActions: endsTurn) : _buildItem(item),
      );
    }
    // Waiting for the model: nothing is streaming and no tool is running.
    final last = _items.lastOrNull;
    // The tool call that raised a request stays running while the request
    // waits; the card is what the user should look at, not a spinner.
    final waitingOnUser = _items.any((i) => i is _RequestItem && i.state is RequestPending);
    final streaming = last is _AssistantItem || (last is _ToolItem && last.ok == null) || waitingOnUser;
    if (_running && !streaming) {
      children.add(const SizedBox(height: TRSpacing.medium));
      children.add(const _Thinking());
    }
    return SelectionArea(
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: _onMetrics,
        child: ListView(
          controller: _scroll,
          padding: const EdgeInsets.symmetric(vertical: TRSpacing.extraLarge),
          children: [for (final c in children) _centered(_hPad(c))],
        ),
      ),
    );
  }

  Widget _buildItem(_Item item) => switch (item) {
    _UserItem(:final text) => Align(
      alignment: Alignment.centerRight,
      child: FractionallySizedBox(
        widthFactor: 0.85,
        alignment: Alignment.centerRight,
        child: Align(
          alignment: Alignment.centerRight,
          child: TRChatUserBubble(child: TRText(text)),
        ),
      ),
    ),
    _AssistantItem(:final text) => _AssistantMessage(text: text),
    _ErrorItem(:final message) => TRAlert(
      variant: TRStatusVariant.danger,
      icon: const Icon(LucideIcons.circleAlert),
      title: const Text('Something went wrong'),
      description: Text(message),
    ),
    final _ToolItem t => _ToolCall(item: t),
    final _RequestItem r => RequestCard(
      key: ValueKey(r.id),
      id: r.id,
      request: r.request,
      state: r.state,
      responder: this,
    ),
    _ImageItem(:final bytes) => _Screenshot(bytes: bytes),
    _NoticeItem(:final message) => TRChatStatusRow(
      label: message,
      status: TRChatToolStatus.denied,
      icon: LucideIcons.circleStop,
    ),
  };
}

/// Centers a column of at most [_maxContentWidth] and makes [child] fill it,
/// so content inside starts at the column's left edge instead of being
/// shrink-wrapped and centered.
Widget _centered(Widget child) => Center(
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: _maxContentWidth + TRSpacing.large * 2),
    child: SizedBox(width: double.infinity, child: child),
  ),
);

Widget _hPad(Widget child) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: TRSpacing.large),
  child: child,
);

class _AssistantMessage extends StatelessWidget {
  const _AssistantMessage({required this.text, this.showActions = true});

  final String text;
  final bool showActions;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRSpacing.extraSmall,
      children: [
        ChatMarkdown(text),
        if (showActions) CopyIconButton(text: text, label: 'Copy message'),
      ],
    );
  }
}

class _Thinking extends StatelessWidget {
  const _Thinking();

  @override
  Widget build(BuildContext context) =>
      const TRChatStatusRow(label: 'Thinking…', status: TRChatToolStatus.running);
}

/// Human label for a tool call: what the agent is doing, not the raw name.
({IconData icon, String label, String? detail}) _describe(String name, Object? args) {
  final a = args is Map ? args : const {};
  final env = a['env'] as String?;
  String where(String s) => env == null ? s : '$s · $env';
  return switch (name) {
    'env_list' => (icon: LucideIcons.server, label: 'List environments', detail: null),
    'env_exec' => (
      icon: LucideIcons.squareTerminal,
      label: where('Run a command'),
      detail: a['cmd'] as String?,
    ),
    'env_read_file' => (
      icon: LucideIcons.fileText,
      label: where('Read a file'),
      detail: a['path'] as String?,
    ),
    'env_write_file' => (
      icon: LucideIcons.filePen,
      label: where('Write a file'),
      detail: a['path'] as String?,
    ),
    'env_list_dir' => (
      icon: LucideIcons.folderOpen,
      label: where('List a folder'),
      detail: a['path'] as String?,
    ),
    'env_status' => (icon: LucideIcons.activity, label: where('Check status'), detail: null),
    'env_snapshot' => (
      icon: LucideIcons.camera,
      label: where('Save a snapshot'),
      detail: a['label'] as String?,
    ),
    'env_repair' => (
      icon: LucideIcons.wrench,
      label: where('Repair the environment'),
      detail: a['level'] as String?,
    ),
    'mcp_add' => (icon: LucideIcons.plug, label: 'Add a service', detail: a['title'] as String?),
    'skill_read' => (icon: LucideIcons.bookOpenText, label: 'Read a skill', detail: a['name'] as String?),
    'skill_install' => (
      icon: LucideIcons.bookOpenText,
      label: where('Install a skill'),
      detail: a['name'] as String?,
    ),
    'skill_write' => (icon: LucideIcons.bookOpenText, label: 'Save a skill', detail: a['name'] as String?),
    'skill_delete' => (icon: LucideIcons.bookOpenText, label: 'Delete a skill', detail: a['name'] as String?),
    'browser_open' => (icon: LucideIcons.globe, label: 'Open a page', detail: a['url'] as String?),
    'browser_click' => (icon: LucideIcons.mousePointerClick, label: 'Click', detail: null),
    'browser_type' => (icon: LucideIcons.textCursorInput, label: 'Type', detail: a['text'] as String?),
    'browser_press' => (icon: LucideIcons.keyboard, label: 'Press a key', detail: a['key'] as String?),
    'browser_scroll' => (icon: LucideIcons.arrowDownUp, label: 'Scroll', detail: null),
    'browser_back' => (icon: LucideIcons.arrowLeft, label: 'Go back', detail: null),
    'browser_snapshot' => (icon: LucideIcons.globe, label: 'Read the page', detail: null),
    'browser_screenshot' => (icon: LucideIcons.camera, label: 'Take a screenshot', detail: null),
    'browser_login' => (icon: LucideIcons.keyRound, label: 'Sign in from the vault', detail: null),
    'browser_close' => (icon: LucideIcons.globe, label: 'Close the browser', detail: null),
    _ when name.startsWith('mcp__') => (icon: LucideIcons.plug, label: _mcpLabel(name), detail: null),
    _ => (icon: LucideIcons.wrench, label: name, detail: null),
  };
}

/// `mcp__github__list_issues` -> `github · list_issues`.
String _mcpLabel(String name) {
  final parts = name.substring(5).split('__');
  return parts.length < 2 ? name : '${parts[0]} · ${parts.sublist(1).join('__')}';
}

class _ToolCall extends StatelessWidget {
  const _ToolCall({required this.item});

  final _ToolItem item;

  @override
  Widget build(BuildContext context) {
    final d = _describe(item.name, item.arguments);
    final output = item.output ?? '';
    // A call the user denied or cancelled did not happen; it must not read
    // as done.
    final denied = output.startsWith('The user denied') || output.startsWith("error: the user's policy");
    final cancelled = output == 'Cancelled by the user.';
    final status = switch (item.ok) {
      null => TRChatToolStatus.running,
      _ when denied || cancelled => TRChatToolStatus.denied,
      true => TRChatToolStatus.succeeded,
      false => TRChatToolStatus.failed,
    };
    return TRChatToolDisclosure(
      icon: d.icon,
      label: d.label,
      secondaryLabel: d.detail == null ? null : _oneLine(d.detail!),
      status: status,
      statusLabel: switch (status) {
        TRChatToolStatus.running => 'Running',
        TRChatToolStatus.failed => 'Failed',
        TRChatToolStatus.denied => cancelled ? 'Cancelled' : 'Not allowed',
        _ => 'Done',
      },
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.small,
        children: [
          if (item.name == 'env_exec' && d.detail != null)
            CodeBlock(text: '\$ ${d.detail}', language: 'bash')
          else
            CodeBlock(text: const JsonEncoder.withIndent('  ').convert(item.arguments), language: 'json'),
          if (item.output != null) CodeBlock(text: item.output!.trimRight(), wrap: true),
        ],
      ),
    );
  }

  static String _oneLine(String s) {
    final line = s.split('\n').first;
    return line.length > 80 ? '${line.substring(0, 80)}…' : line;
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
      child: Text(offline ? 'Offline · reconnecting' : 'Connecting'),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPick, this.project});

  final ValueChanged<String> onPick;
  final Project? project;

  static const _suggestions = [
    (LucideIcons.server, 'What environments can you use right now?'),
    (LucideIcons.squareTerminal, 'Check the OS and installed tools in sandbox-1'),
    (LucideIcons.fileCode, 'Write a Python script in sandbox-1 that prints the date, and run it'),
    (LucideIcons.wrench, 'Take a snapshot of sandbox-1 before I install anything'),
  ];

  static const _projectSuggestions = [
    (LucideIcons.bookOpenText, 'Summarize this project and its instructions'),
    (LucideIcons.folderTree, 'Show me how this project is organized'),
    (LucideIcons.gitBranch, 'What changed recently in this project?'),
    (LucideIcons.listChecks, 'Run the project\'s tests and tell me what fails'),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final project = this.project;
    final suggestions = project == null ? _suggestions : _projectSuggestions;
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
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: colors.surfaceMuted,
                      borderRadius: const BorderRadius.all(TRRadii.extraLarge),
                    ),
                    child: Icon(LucideIcons.sparkles, color: colors.primaryForeground),
                  ),
                  Column(
                    spacing: TRSpacing.extraSmall,
                    children: [
                      const TRText(
                        'How can I help?',
                        variant: TRTextVariant.headingMd,
                        align: TRTextAlign.center,
                      ),
                      TRText(
                        project == null
                            ? 'I work in your sandboxes and connected computers.'
                            : 'I work in ${project.name} (${project.path} on ${project.env}) and follow its AGENTS.md.',
                        color: TRTextColor.muted,
                        align: TRTextAlign.center,
                      ),
                    ],
                  ),
                  LayoutBuilder(
                    builder: (context, c) {
                      final columns = c.maxWidth >= 480 ? 2 : 1;
                      final width = (c.maxWidth - TRSpacing.small * (columns - 1)) / columns;
                      return Wrap(
                        spacing: TRSpacing.small,
                        runSpacing: TRSpacing.small,
                        children: [
                          for (final (icon, text) in suggestions)
                            SizedBox(
                              width: width,
                              child: _Suggestion(icon: icon, text: text, onTap: () => onPick(text)),
                            ),
                        ],
                      );
                    },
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

class _Suggestion extends StatefulWidget {
  const _Suggestion({required this.icon, required this.text, required this.onTap});

  final IconData icon;
  final String text;
  final VoidCallback onTap;

  @override
  State<_Suggestion> createState() => _SuggestionState();
}

class _SuggestionState extends State<_Suggestion> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Semantics(
      button: true,
      label: widget.text,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: TRMotion.fast,
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.all(TRSpacing.medium),
            decoration: BoxDecoration(
              color: _hover ? colors.surfaceHover : colors.surface,
              border: Border.all(color: colors.border),
              borderRadius: const BorderRadius.all(TRRadii.large),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.medium,
              children: [
                Icon(widget.icon, size: 16, color: colors.textMuted),
                Expanded(child: TRText(widget.text, variant: TRTextVariant.bodySm)),
              ],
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
      label: 'Browser screenshot',
      child: GestureDetector(
        onTap: () => showTRDialog<void>(
          context: context,
          builder: (_) => TRDialog(
            title: const Text('Browser screenshot'),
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
