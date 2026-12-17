import 'dart:async';
import 'dart:convert';

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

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

class ChatPage extends StatefulWidget {
  const ChatPage({required this.config, super.key});

  final CoreConfig config;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  late final ChatConnection _conn = ChatConnection(widget.config);
  StreamSubscription<CoreEvent>? _sub;
  final _items = <_Item>[];
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _busy = false;
  String? _connectError;

  @override
  void initState() {
    super.initState();
    _sub = _conn.events.listen(_onEvent);
    _conn.connect().catchError((Object e) {
      if (mounted) setState(() => _connectError = '$e');
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _conn.close();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onEvent(CoreEvent e) {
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _send() {
    final text = _input.text.trim();
    if (text.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _items.add(_UserItem(text));
      _busy = true;
    });
    _conn.send(text);
  }

  void _reset() {
    _conn.reset();
    setState(_items.clear);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        TRPaneHeader(
          title: const Text('Chat'),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _busy ? null : _reset,
              child: const Text('New chat'),
            ),
          ],
        ),
        if (_connectError != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: TRAlert(
              variant: TRStatusVariant.danger,
              title: const Text('Not connected'),
              description: Text(_connectError!),
            ),
          ),
        Expanded(
          child: ListView.separated(
            controller: _scroll,
            padding: const EdgeInsets.all(16),
            itemCount: _items.length + (_busy ? 1 : 0),
            separatorBuilder: (_, _) => const SizedBox(height: 12),
            itemBuilder: (context, i) {
              if (i == _items.length) {
                return const TRChatStatusRow(label: 'Working…', status: TRChatToolStatus.running);
              }
              return _buildItem(_items[i]);
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: 8,
            children: [
              Expanded(
                child: TRTextField(
                  controller: _input,
                  placeholder: 'Ask AGENT…',
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _send(),
                ),
              ),
              TRButton(
                intent: TRIntent.primary,
                loading: _busy,
                onPressed: _busy ? null : _send,
                child: const Text('Send'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildItem(_Item item) => switch (item) {
    _UserItem(:final text) => Align(
      alignment: Alignment.centerRight,
      child: TRChatUserBubble(child: SelectableText(text)),
    ),
    _AssistantItem(:final text) => TRChatMessageRow(
      icon: Icons.auto_awesome,
      tone: TRChatMessageTone.defaultTone,
      child: MarkdownBody(
        data: text,
        selectable: true,
        onTapLink: (_, href, _) {
          final uri = href == null ? null : Uri.tryParse(href);
          if (uri != null) launchUrl(uri);
        },
      ),
    ),
    _ErrorItem(:final message) => TRChatMessageRow(
      icon: Icons.error_outline,
      tone: TRChatMessageTone.danger,
      child: SelectableText(message),
    ),
    final _ToolItem t => TRChatToolDisclosure(
      icon: Icons.terminal,
      label: t.name,
      secondaryLabel: _summary(t.arguments),
      status: switch (t.ok) {
        null => TRChatToolStatus.running,
        true => TRChatToolStatus.succeeded,
        false => TRChatToolStatus.failed,
      },
      statusLabel: switch (t.ok) {
        null => 'Running',
        true => 'Done',
        false => 'Failed',
      },
      details: TRCodeBlock(
        code: [
          const JsonEncoder.withIndent('  ').convert(t.arguments),
          if (t.output != null) ...['', t.output!],
        ].join('\n'),
      ),
    ),
  };

  String? _summary(Object? args) {
    if (args is! Map) return null;
    final env = args['env'];
    final cmd = args['cmd'] ?? args['path'] ?? args['level'];
    return [?env, ?cmd].join(' · ');
  }
}
