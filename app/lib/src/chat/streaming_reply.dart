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
    this.actions,
    super.key,
  });

  final String text;
  final bool streaming;
  final bool complete;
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
    if (_reduceMotion ||
        widget.text.length > 512 ||
        (!widget.streaming && !_finishing) ||
        !widget.text.startsWith(oldWidget.text)) {
      _flush();
      return;
    }
    if (oldWidget.text == widget.text) return;
    // Don't reparse an entire long document every frame, or expose partial
    // Markdown blocks in a pasted multi-line chunk.
    final pending = widget.text.substring(_shown.length);
    if (pending.length > 128 || pending.contains('\n')) {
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
      body: widget.streaming && _shown.length > 512
          ? _LiveDocument(_shown)
          : ChatMarkdown(_shown, transcript: true),
      footer: done
          ? TweenAnimationBuilder<double>(
              tween: Tween(begin: _finishing && !_reduceMotion ? 0 : 1, end: 1),
              duration: _reduceMotion ? Duration.zero : TRMotion.fast,
              builder: (_, value, child) => Opacity(opacity: value, child: child),
              child: widget.actions ?? CopyIconButton(text: widget.text, label: context.l10n.chatCopyMessage),
            )
          : widget.complete || widget.streaming
          ? const SizedBox.shrink()
          : null,
    );
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }
}

/// Reuse the painted prefix while the model appends more paragraphs. Split
/// only before an unindented paragraph, outside fences. Reference definitions
/// and HTML require document-wide context; leave those to the full parser.
/// On completion the ordinary renderer always receives the original source.
class _LiveDocument extends StatefulWidget {
  const _LiveDocument(this.source);
  final String source;
  @override
  State<_LiveDocument> createState() => _LiveDocumentState();
}

class _LiveDocumentState extends State<_LiveDocument> {
  final _blocks = <Widget>[];
  int _start = 0;
  int _lineStart = 0;
  String? _openFence;
  bool _blank = false;
  bool _fullDocument = false;
  bool _plain = true;

  static final _context = RegExp(r'^ {0,3}(?:\[.+?\]:|<)', multiLine: true);
  static final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
  static final _boundary = RegExp(r'^[^\s>~`*+\-\d|]', unicode: true);
  // Conservative prose subset: no indentation, list markers, escapes,
  // entities, HTML, inline syntax, email or URL schemes. Bare www. links
  // can span updates, so overlap the previous scan by three characters.
  static final _nonProse = RegExp(
    r'^[\s\d]|[\x00-\x1f!"#$%&\x27()*+\-/:;<=>@\[\\\]^_`{|}~]|www\.',
    caseSensitive: false,
  );

  @override
  void initState() {
    super.initState();
    _append(0);
  }

  @override
  void didUpdateWidget(_LiveDocument oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.source, oldWidget.source)) return;
    if (widget.source.startsWith(oldWidget.source)) {
      _append(oldWidget.source.length);
    } else {
      _blocks.clear();
      _start = _lineStart = 0;
      _openFence = null;
      _blank = _fullDocument = false;
      _plain = true;
      _append(0);
    }
  }

  void _append(int from) {
    if (_fullDocument) return;
    final text = widget.source;
    // A definition can finish on the previously unterminated line. Ordinary
    // long lines only need a prefix check, not another document-wide search.
    if (_context.matchAsPrefix(text, _lineStart) != null || _context.allMatches(text, from).isNotEmpty) {
      _fullDocument = true;
      _blocks.clear();
      return;
    }
    if (_plain && _nonProse.allMatches(text, from > 3 ? from - 3 : 0).isNotEmpty) _plain = false;

    // Commit fence state only at a newline: an unfinished closing fence
    // could still acquire trailing characters in the next delta.
    var end = text.indexOf('\n', from);
    while (end >= 0) {
      _splitBeforeLine(text);
      final line = text.substring(_lineStart, end);
      final marker = _fence.firstMatch(line);
      if (marker != null) {
        final open = _openFence;
        if (open == null) {
          _openFence = marker[1]!;
        } else if (marker[1]!.startsWith(open) && marker[2]!.trim().isEmpty) {
          _openFence = null;
        }
      }
      _blank = line.isEmpty;
      _lineStart = end + 1;
      end = text.indexOf('\n', _lineStart);
    }
    _splitBeforeLine(text);
  }

  void _splitBeforeLine(String text) {
    if (!_blank || _openFence != null || _lineStart - _start < 384 || _lineStart == text.length) return;
    if (!_boundary.hasMatch(text[_lineStart])) return;
    _blocks.add(RepaintBoundary(child: ChatMarkdown(text.substring(_start, _lineStart), transcript: true)));
    _start = _lineStart;
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.source;
    if (_fullDocument) return ChatMarkdown(text, transcript: true);
    if (_plain && text.length >= 16000) {
      return Text(text.trimRight(), style: TRChatTypography.body.copyWith(color: context.tinyrackTheme.text));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRChatTypography.blockSpacing,
      children: [..._blocks, ChatMarkdown(text.substring(_start), transcript: true)],
    );
  }
}
