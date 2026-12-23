import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'reply_selection.dart';

/// Apply the reveal to parsed prose, not Markdown syntax. Text layout and the
/// selection/copy source are final from the first frame of each delta.
class ReplyFade extends InheritedWidget {
  const ReplyFade({required this.added, required super.child, super.key});
  final int added;

  static Widget paragraph(BuildContext context, Text text) {
    final scope = context.dependOnInheritedWidgetOfExactType<ReplyFade>();
    if (scope == null) return text;
    return _Paragraph(text, scope.added);
  }

  @override
  bool updateShouldNotify(ReplyFade oldWidget) => added != oldWidget.added;
}

class _Paragraph extends StatefulWidget {
  const _Paragraph(this.text, this.added);
  final Text text;
  final int added;
  @override
  State<_Paragraph> createState() => _ParagraphState();
}

class _ParagraphState extends State<_Paragraph> with SingleTickerProviderStateMixin {
  late final _clock = AnimationController.unbounded(vsync: this);
  // UTF-16 ranges align with TextSpan, but each range is one grapheme.
  final _queue = <({int start, int end, double at})>[];
  String _plain = '';
  static const _limit = 96;
  static final _fade = TRMotion.fast.inMilliseconds.toDouble();
  static final _window = TRMotion.normal.inMilliseconds.toDouble();

  @override
  void initState() {
    super.initState();
    _update(initial: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && _queue.isNotEmpty) {
      _clock.stop();
      _queue.clear();
    }
  }

  @override
  void didUpdateWidget(_Paragraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    _update();
  }

  void _update({bool initial = false}) {
    var old = _plain;
    _plain = widget.text.data ?? widget.text.textSpan!.toPlainText(includeSemanticsLabels: false);
    if (initial && widget.added == 0) return;
    if (initial && widget.added < _plain.length) {
      // Rebuilding an existing paragraph (e.g. at a Markdown boundary)
      // must not replay its settled prefix.
      return;
    }
    if (old == _plain) return;
    if (widget.added == 0 || !_plain.startsWith(old)) {
      _clock.stop();
      _queue.clear();
      return;
    }
    final now = _clock.value;
    _queue.removeWhere((g) => g.at + _fade <= now);
    // Re-segment the last grapheme too: a combining mark or ZWJ can join
    // across two network updates. Never dim an already settled character.
    if (_plain.length - old.length > _limit * 2) {
      _queue.clear();
      // Work backwards for huge pastes instead of enqueueing the whole reply.
      final tail = _plain.characters.takeLast(_limit).string;
      old = _plain.substring(0, _plain.length - tail.length);
    }
    final joined = old.isEmpty ? '' : old.characters.last;
    var start = old.length - joined.length;
    final chars = _plain.substring(start).characters.iterator;
    if (joined.isNotEmpty && chars.moveNext()) {
      start += chars.current.length;
      if (_queue.isNotEmpty) {
        final last = _queue.removeLast();
        _queue.add((start: last.start, end: start, at: last.at));
      }
    }
    while (chars.moveNext()) {
      final end = start + chars.current.length;
      _queue.add((start: start, end: end, at: double.infinity));
      start = end;
    }
    if (_queue.length > _limit) _queue.removeRange(0, _queue.length - _limit);
    if (_queue.isEmpty) return;
    // A short delta gets one character every 24 ms. Compress only future
    // starts when backlogged; existing starts may move earlier, never later.
    final first = _queue.indexWhere((g) => g.at > now);
    if (first < 0) return;
    final pending = _queue.length - first;
    final step = (_window / pending).clamp(0.0, 24.0);
    var at = first == 0 ? now : (_queue[first - 1].at + step).clamp(now, now + step);
    for (var i = first; i < _queue.length; i++) {
      final g = _queue[i];
      if (g.at < at) at = g.at;
      _queue[i] = (start: g.start, end: g.end, at: at);
      at += step;
    }
    final until = _queue.last.at + _fade;
    _clock.animateTo(until, duration: Duration(microseconds: ((until - now) * 1000).ceil()));
  }

  double _opacity(double elapsed) => TRMotion.easeOut.transform((elapsed / _fade).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _clock,
    builder: (context, _) {
      final text = widget.text;
      Widget selectable(Text value) =>
          SelectionContainer.maybeOf(context) != null && !_plain.contains('\uFFFC')
          ? ReplySelection(value)
          : value;
      final now = _clock.value;
      if (_queue.isEmpty || now >= _queue.last.at + _fade) return selectable(text);
      var index = 0, offset = 0;
      InlineSpan paint(InlineSpan span, Color inherited) {
        if (span is! TextSpan) {
          offset += 1;
          return span;
        }
        final color = span.style?.color ?? inherited;
        final value = span.text ?? '';
        final begin = offset;
        final end = offset + value.length;
        final parts = <InlineSpan>[];
        var cursor = offset;
        while (index < _queue.length && _queue[index].end <= cursor) {
          index++;
        }
        while (index < _queue.length && _queue[index].start < end) {
          final g = _queue[index];
          if (g.start > cursor) {
            parts.add(
              TextSpan(text: value.substring(cursor - offset, g.start - offset), recognizer: span.recognizer),
            );
            cursor = g.start;
          }
          final stop = g.end.clamp(cursor, end);
          final opacity = _opacity(now - g.at);
          parts.add(
            TextSpan(
              text: value.substring(cursor - offset, stop - offset),
              recognizer: span.recognizer,
              style: TextStyle(color: color.withValues(alpha: color.a * opacity)),
            ),
          );
          cursor = stop;
          if (g.end > end) break;
          index++;
        }
        offset = end;
        if (parts.isEmpty && span.children == null) return span;
        if (cursor < end) {
          parts.add(TextSpan(text: value.substring(cursor - begin), recognizer: span.recognizer));
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          parts.add(paint(child, color));
        }
        return TextSpan(
          style: span.style,
          children: parts,
          recognizer: span.recognizer,
          semanticsLabel: span.semanticsLabel,
          mouseCursor: span.mouseCursor,
          onEnter: span.onEnter,
          onExit: span.onExit,
          locale: span.locale,
          spellOut: span.spellOut,
        );
      }

      final root = text.textSpan ?? TextSpan(text: text.data);
      return selectable(
        Text.rich(
          paint(root, text.style?.color ?? context.tinyrackTheme.text),
          style: text.style,
          textAlign: text.textAlign,
          textScaler: text.textScaler,
          strutStyle: text.strutStyle,
        ),
      );
    },
  );

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }
}
