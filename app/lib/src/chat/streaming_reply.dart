import 'dart:async';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';

import 'chat_markdown.dart';
import 'reply_fade.dart';
import 'reply_selection.dart';

/// Keep the action rail mounted while the live turn finishes. Restored turns
/// start opaque; a pending turn reserves space without mounting any controls.
class ReplyActions extends StatelessWidget {
  const ReplyActions({required this.child, this.fresh = false, super.key});

  final Widget? child;
  final bool fresh;

  @override
  Widget build(BuildContext context) {
    final content = child ?? SizedBox(height: TRControlMetrics.heightOf(UnumSize.secondary(context)));
    if (MediaQuery.disableAnimationsOf(context)) return content;
    final target = child == null ? 0.0 : 1.0;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: fresh ? 0.0 : target, end: target),
      duration: TRMotion.slow,
      curve: TRMotion.easeOut,
      builder: (_, value, child) => IgnorePointer(
        ignoring: value == 0,
        child: Opacity(opacity: value, child: child),
      ),
      child: content,
    );
  }
}

/// Pace only the live tail. History and the canonical text used for copying
/// never depend on animation frames or network chunk boundaries.
class StreamingReply extends StatefulWidget {
  const StreamingReply({
    required this.text,
    required this.latest,
    required this.streaming,
    required this.complete,
    this.actions,
    this.fresh = false,
    this.reserveActions = true,
    super.key,
  });

  final String text;
  final bool latest;
  final bool streaming;
  final bool reserveActions;
  final bool fresh;
  final bool complete;
  final Widget? actions;

  @override
  State<StreamingReply> createState() => _StreamingReplyState();
}

// A large table, fence or HTML document may never reach a safe split.
// Bound the input to the live parser, not the canonical reply.
const _liveBudget = 8192;

class _StreamingReplyState extends State<StreamingReply> {
  late int _added = widget.fresh ? widget.text.length : 0;
  late bool _finishing = widget.latest && widget.complete && widget.fresh;
  // Retain only documents already laid out live. Never re-segment restored
  // history or keep a stale prefix after a replacement. Document-wide syntax
  // and fences still go through the canonical single parser.
  bool _retainTables = false;
  static final _table = RegExp(r'^ {0,3}\|[ \t]*:?-+[ \t]*:?[ \t]*\|', multiLine: true);
  static final _unsafe = RegExp(r'^ {0,3}(?:<|`{3}|~{3})|\]:', multiLine: true);

  bool _draining = false;
  Timer? _settle;

  @override
  void didUpdateWidget(StreamingReply oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.latest && oldWidget.streaming && !widget.streaming) {
      final text = widget.text;
      _retainTables =
          oldWidget.text.length > 512 &&
          text.startsWith(oldWidget.text) &&
          _table.hasMatch(text) &&
          !_unsafe.hasMatch(text);
    } else if (widget.streaming || widget.text != oldWidget.text) {
      _retainTables = false;
    }
    // A completed row may still be draining when the next turn starts.
    if (!widget.latest) {
      _settle?.cancel();
      _draining = _finishing = false;
      _added = 0;
      return;
    }
    _finishing = widget.complete && (oldWidget.streaming || _finishing);
    if (_retainTables || widget.text.length > _liveBudget) {
      // Skip the settling pass: replace any raw preview immediately on finish.
      _settle?.cancel();
      _draining = false;
      _added = 0;
      return;
    }
    // Keep the cached document mounted while its final letters settle.
    if (oldWidget.streaming &&
        widget.complete &&
        oldWidget.text.length > 512 &&
        widget.text.startsWith(oldWidget.text) &&
        !MediaQuery.disableAnimationsOf(context)) {
      _draining = true;
      _settle?.cancel();
      _settle = Timer(TRMotion.normal + TRMotion.fast, () => setState(() => _draining = false));
    }
    // A long delta can commit multiple blocks. Do not replay existing text.
    final crossedCacheThreshold = oldWidget.text.length <= 512 && widget.text.length > 512;
    _added = !crossedCacheThreshold && widget.text.startsWith(oldWidget.text)
        ? widget.text.length - oldWidget.text.length
        : 0;
  }

  @override
  void dispose() {
    _settle?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final live = widget.latest && (widget.streaming || (_draining && !reduceMotion));
    final document = _retainTables || live || (widget.latest && _finishing && widget.text.length <= 512);
    final inset = TRChatInset(
      child: document
          ? _LiveDocument(widget.text, reduceMotion ? 0 : _added, finalTables: _retainTables)
          : ChatMarkdown(widget.text, transcript: true),
    );
    final body = document ? ReplySelectionScope(child: inset) : inset;
    final actions = widget.complete
        ? widget.actions ??
              TRChatInset.actions(
                child: CopyIconButton(text: widget.text, label: context.l10n.chatCopyMessage),
              )
        : null;
    if (!widget.latest) return TRChatResponse(body: body, footer: actions);
    return TRChatResponse(
      body: body,
      footer: widget.complete || widget.streaming && widget.reserveActions
          ? ReplyActions(fresh: _finishing, child: actions)
          : null,
    );
  }
}

/// Reuse the painted prefix while the model appends more paragraphs. Split
/// only before an unindented paragraph, outside fences. Reference definitions
/// and HTML require document-wide context; leave those to the full parser.
/// On completion retained tables must render even an oversized raw tail.
class _LiveDocument extends StatefulWidget {
  const _LiveDocument(this.source, this.added, {required this.finalTables});
  final bool finalTables;
  final int added;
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
  bool _invalidated = false;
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
    _invalidated = false;
    if (_fullDocument) return;
    final text = widget.source;
    // A definition can finish on the previously unterminated line. Ordinary
    // long lines only need a prefix check, not another document-wide search.
    if (_context.matchAsPrefix(text, _lineStart) != null || _context.allMatches(text, from).isNotEmpty) {
      _invalidated = from > 0;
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

  Widget _preview(String text) => ReplyFade.paragraph(
    context,
    Text(text, style: TRChatTypography.body.copyWith(color: context.tinyrackTheme.text)),
  );

  // Keep the live block mounted as it becomes part of the cached prefix.
  Widget _block(String text, int added) => ReplyFade(
    added: added,
    child: RepaintBoundary(child: ChatMarkdown(text, transcript: true)),
  );

  void _splitBeforeLine(String text) {
    if (text.length <= 512) return;
    if (!_blank || _openFence != null || _lineStart - _start < 384 || _lineStart == text.length) return;
    if (!_boundary.hasMatch(text[_lineStart])) return;
    // Committed blocks are history, even if the live suffix is still fading.
    _blocks.add(_block(text.substring(_start, _lineStart), 0));
    _start = _lineStart;
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.source;
    final added = widget.added;
    if (_fullDocument) {
      if (!widget.finalTables && text.length > _liveBudget) return _preview(text);
      return ReplyFade(added: _invalidated ? 0 : added, child: ChatMarkdown(text, transcript: true));
    }
    if (_plain && text.length >= 16000) {
      return ReplyFade(
        added: added,
        child: Builder(
          builder: (context) => ReplyFade.paragraph(
            context,
            Text(text.trimRight(), style: TRChatTypography.body.copyWith(color: context.tinyrackTheme.text)),
          ),
        ),
      );
    }
    final tail = text.substring(_start);
    // Allow extra space for a single paragraph with inline syntax.
    final budget = _lineStart > _start ? _liveBudget : 3 * _liveBudget;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRChatTypography.blockSpacing,
      children: [
        ..._blocks,
        !widget.finalTables && tail.length > budget ? _preview(tail) : _block(tail, added),
      ],
    );
  }
}
