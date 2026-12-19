import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'chat_markdown.dart';

/// Pace only the live tail. History and the canonical text used for copying
/// never depend on animation frames or network chunk boundaries.
class StreamingReply extends StatefulWidget {
  const StreamingReply({
    required this.text,
    required this.streaming,
    required this.complete,
    this.progress,
    this.actions,
    super.key,
  });

  final String text;
  final bool streaming;
  final bool complete;
  final Widget? progress;
  final Widget? actions;

  @override
  State<StreamingReply> createState() => _StreamingReplyState();
}

class _StreamingReplyState extends State<StreamingReply> with SingleTickerProviderStateMixin {
  late final _reveal = AnimationController(vsync: this, duration: TRMotion.fast)..addListener(_advance);
  late String _shown = widget.text;
  bool _reduceMotion = false;
  bool _finishing = false;
  int _start = 0;
  List<String> _tail = const [];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (_reduceMotion) _flush();
  }

  @override
  void didUpdateWidget(StreamingReply oldWidget) {
    super.didUpdateWidget(oldWidget);
    _finishing = widget.complete && (oldWidget.streaming || _finishing);
    if (_reduceMotion || (!widget.streaming && !_finishing) || !widget.text.startsWith(oldWidget.text)) {
      _flush();
      return;
    }
    if (oldWidget.text == widget.text) return;
    // Don't reparse an entire long document every frame, or expose partial
    // Markdown blocks in a pasted multi-line chunk.
    final pending = widget.text.substring(_shown.length);
    if (pending.length > 128 || pending.contains('\n') || widget.text.length > 8192) {
      _flush();
      return;
    }
    _tail = pending.characters.toList();
    if (_tail.length < 2) {
      _flush();
      return;
    }
    _start = _shown.length;
    // More deltas can join this window, but never postpone its deadline.
    if (!_reveal.isAnimating) _reveal.forward(from: 0);
  }

  void _advance() {
    final count = (_tail.length * _reveal.value).ceil();
    final next = widget.text.substring(0, _start) + _tail.take(count).join();
    if (next != _shown) setState(() => _shown = next);
  }

  void _flush() {
    _reveal.stop();
    _shown = widget.text;
    _tail = const [];
  }

  @override
  Widget build(BuildContext context) {
    final done = widget.complete && _shown == widget.text;
    return TRChatResponse(
      body: ChatMarkdown(_shown),
      footer: done
          ? TweenAnimationBuilder<double>(
              tween: Tween(begin: _finishing && !_reduceMotion ? 0 : 1, end: 1),
              duration: _reduceMotion ? Duration.zero : TRMotion.fast,
              builder: (_, value, child) => Opacity(opacity: value, child: child),
              child: widget.actions ?? CopyIconButton(text: widget.text, label: context.l10n.chatCopyMessage),
            )
          : widget.progress ?? (widget.complete ? const SizedBox.shrink() : null),
    );
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }
}
