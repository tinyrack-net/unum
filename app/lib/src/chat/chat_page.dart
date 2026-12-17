import 'dart:async';
import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'chat_markdown.dart';

/// Reading width of the transcript. Wider lines are hard to read.
const double _maxContentWidth = 760;

sealed class _Item {}

class _UserItem extends _Item {
  _UserItem(this.text);
  final String text;
}

class _AssistantItem extends _Item {
  _AssistantItem(this.text);
  final String text;
}

class _ToolItem extends _Item {
  _ToolItem(this.id, this.name, this.arguments);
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

enum _Link { connecting, online, offline }

class ChatPage extends StatefulWidget {
  const ChatPage({required this.config, this.leading, super.key});

  final CoreConfig config;

  /// Widget shown before the title, e.g. the mobile navigation trigger.
  final Widget? leading;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  ChatConnection? _conn;
  StreamSubscription<CoreEvent>? _sub;
  final _items = <_Item>[];
  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  final _scroll = ScrollController();
  bool _busy = false;
  bool _followBottom = true;
  _Link _link = _Link.connecting;
  Timer? _retry;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _connect();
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
    final conn = ChatConnection(widget.config);
    _conn = conn;
    setState(() => _link = _Link.connecting);
    _sub = conn.events.listen(_onEvent);
    try {
      await conn.connect();
      if (mounted && identical(conn, _conn)) setState(() => _link = _Link.online);
    } catch (_) {
      _lost();
    }
  }

  /// The server keeps no conversation yet, so a dropped connection ends the
  /// running turn. Reconnect in the background.
  void _lost() {
    if (!mounted) return;
    setState(() {
      _link = _Link.offline;
      if (_busy) {
        _busy = false;
        _items.add(_ErrorItem('Connection lost. The reply was interrupted.'));
      }
    });
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 3), _connect);
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final atBottom = _scroll.position.maxScrollExtent - _scroll.offset < 48;
    if (atBottom != _followBottom) setState(() => _followBottom = atBottom);
  }

  void _scrollToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if (animate) {
        _scroll.animateTo(target, duration: TRMotion.normal, curve: TRMotion.standard);
      } else {
        _scroll.jumpTo(target);
      }
    });
  }

  void _onEvent(CoreEvent e) {
    if (e is CoreError && e.message == ChatConnection.disconnected) {
      _lost();
      return;
    }
    setState(() {
      switch (e) {
        case AssistantMessage(:final text):
          _items.add(_AssistantItem(text));
        case ToolCallEvent(:final id, :final name, :final arguments):
          _items.add(_ToolItem(id, name, arguments));
        case ToolResultEvent(:final id, :final ok, :final output):
          for (final item in _items.whereType<_ToolItem>()) {
            if (item.id == id) {
              item.ok = ok;
              item.output = output;
            }
          }
        case TurnDone():
          _busy = false;
        case CoreError(:final message):
          _items.add(_ErrorItem(message));
      }
    });
    if (_followBottom) _scrollToBottom();
  }

  void _send(String text) {
    if (_busy || _link != _Link.online) return;
    setState(() {
      _items.add(_UserItem(text));
      _busy = true;
      _followBottom = true;
    });
    _conn?.send(text);
    _scrollToBottom();
  }

  void _newChat() {
    _conn?.reset();
    setState(_items.clear);
    _inputFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final empty = _items.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(
          leading: widget.leading,
          title: const Text('Chat'),
          actions: [
            if (_link != _Link.online) _LinkBadge(link: _link, onRetry: _connect),
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: empty || _busy ? null : _newChat,
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                spacing: TRSpacing.small,
                children: [Icon(LucideIcons.squarePen, size: 16), Text('New chat')],
              ),
            ),
          ],
        ),
        Expanded(
          child: Stack(
            children: [
              empty ? _EmptyState(onPick: _pickSuggestion) : _transcript(),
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
              running: _busy,
              enabled: _link == _Link.online,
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
    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      final prev = i > 0 ? _items[i - 1] : null;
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
      final next = i + 1 < _items.length ? _items[i + 1] : null;
      final endsTurn = next == null ? !_busy : next is _UserItem;
      children.add(
        item is _AssistantItem ? _AssistantMessage(text: item.text, showActions: endsTurn) : _buildItem(item),
      );
    }
    if (_busy) {
      children.add(const SizedBox(height: TRSpacing.medium));
      children.add(const _Thinking());
    }
    return SelectionArea(
      child: ListView(
        controller: _scroll,
        padding: const EdgeInsets.symmetric(vertical: TRSpacing.extraLarge),
        children: [for (final c in children) _centered(_hPad(c))],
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
    'env_list' => (icon: LucideIcons.server, label: 'Listed environments', detail: null),
    'env_exec' => (
      icon: LucideIcons.squareTerminal,
      label: where('Ran a command'),
      detail: a['cmd'] as String?,
    ),
    'env_read_file' => (
      icon: LucideIcons.fileText,
      label: where('Read a file'),
      detail: a['path'] as String?,
    ),
    'env_write_file' => (
      icon: LucideIcons.filePen,
      label: where('Wrote a file'),
      detail: a['path'] as String?,
    ),
    'env_list_dir' => (
      icon: LucideIcons.folderOpen,
      label: where('Listed a folder'),
      detail: a['path'] as String?,
    ),
    'env_status' => (icon: LucideIcons.activity, label: where('Checked status'), detail: null),
    'env_snapshot' => (
      icon: LucideIcons.camera,
      label: where('Saved a snapshot'),
      detail: a['label'] as String?,
    ),
    'env_repair' => (
      icon: LucideIcons.wrench,
      label: where('Repaired the environment'),
      detail: a['level'] as String?,
    ),
    _ => (icon: LucideIcons.wrench, label: name, detail: null),
  };
}

class _ToolCall extends StatelessWidget {
  const _ToolCall({required this.item});

  final _ToolItem item;

  @override
  Widget build(BuildContext context) {
    final d = _describe(item.name, item.arguments);
    final status = switch (item.ok) {
      null => TRChatToolStatus.running,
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
  const _LinkBadge({required this.link, required this.onRetry});

  final _Link link;
  final VoidCallback onRetry;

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
  const _EmptyState({required this.onPick});

  final ValueChanged<String> onPick;

  static const _suggestions = [
    (LucideIcons.server, 'What environments can you use right now?'),
    (LucideIcons.squareTerminal, 'Check the OS and installed tools in sandbox-1'),
    (LucideIcons.fileCode, 'Write a Python script in sandbox-1 that prints the date, and run it'),
    (LucideIcons.wrench, 'Take a snapshot of sandbox-1 before I install anything'),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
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
                  const Column(
                    spacing: TRSpacing.extraSmall,
                    children: [
                      TRText('How can I help?', variant: TRTextVariant.headingMd, align: TRTextAlign.center),
                      TRText(
                        'I work in your sandboxes and connected computers.',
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
                          for (final (icon, text) in _suggestions)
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
