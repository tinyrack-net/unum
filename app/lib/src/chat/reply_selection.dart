import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart' show TRTypography;

/// A streaming prose run (no inline widgets). Flutter's Text replays the
/// last *screen* coordinates after paint when it replaces a fragment. Keep
/// character offsets instead, and paint the highlight until Flutter registers the new fragment.
class ReplySelection extends StatefulWidget {
  const ReplySelection(this.text, {super.key});
  final Text text;

  @override
  State<ReplySelection> createState() => _ReplySelectionState();
}

class _ReplySelectionState extends State<ReplySelection> {
  final _delegate = _ProseDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final defaults = DefaultTextStyle.of(context);
    final selection = DefaultSelectionStyle.of(context);
    var style = defaults.style.merge(text.style);
    if (MediaQuery.boldTextOf(context)) style = style.merge(TextStyle(fontWeight: TRTypography.bold));
    return MouseRegion(
      cursor: selection.mouseCursor ?? SystemMouseCursors.text,
      child: SelectionContainer(
        delegate: _delegate,
        child: _Restore(
          delegate: _delegate,
          child: RichText(
            text: TextSpan(style: style, text: text.data, children: [?text.textSpan]),
            textAlign: text.textAlign ?? defaults.textAlign ?? TextAlign.start,
            textScaler: text.textScaler ?? MediaQuery.textScalerOf(context),
            strutStyle: text.strutStyle,
            textWidthBasis: text.textWidthBasis ?? defaults.textWidthBasis,
            textHeightBehavior: text.textHeightBehavior ?? defaults.textHeightBehavior,
            selectionRegistrar: _delegate,
            selectionColor:
                text.selectionColor ?? selection.selectionColor ?? DefaultSelectionStyle.defaultColor,
          ),
        ),
      ),
    );
  }
}

class _ProseDelegate extends StaticSelectionContainerDelegate {
  SelectedContentRange? _range;
  RenderParagraph? paragraph;

  @override
  void remove(Selectable selectable) {
    _range = selectable.getSelection() ?? _range;
    super.remove(selectable);
  }

  // Flutter registers replacement fragments in a post-frame callback. Fill
  // just that frame's gap with the same boxes RenderParagraph will paint.
  void paintPending(PaintingContext context, Offset offset) {
    final range = _range;
    final color = paragraph?.selectionColor;
    if (range == null || color == null) return;
    final selection = TextSelection(baseOffset: range.startOffset, extentOffset: range.endOffset);
    final paint = Paint()..color = color;
    for (final box in paragraph!.getBoxesForSelection(selection)) {
      context.canvas.drawRect(box.toRect().shift(offset), paint);
    }
  }

  @override
  void didChangeSelectables() {
    final range = _range;
    _range = null;
    final render = paragraph;
    if (range != null && render != null && render.attached && selectables.length == 1) {
      Offset point(int offset) {
        final position = TextPosition(offset: offset.clamp(0, selectables.single.contentLength));
        final caret = render.getOffsetForCaret(position, Rect.zero);
        final bottom = caret.translate(0, render.getFullHeightForCaret(position));
        return render.localToGlobal(Rect.fromPoints(caret, bottom).center);
      }

      updateLastSelectionEdgeLocation(globalSelectionEdgeLocation: point(range.startOffset), forEnd: false);
      updateLastSelectionEdgeLocation(globalSelectionEdgeLocation: point(range.endOffset), forEnd: true);
    }
    super.didChangeSelectables();
  }
}

class _Restore extends SingleChildRenderObjectWidget {
  const _Restore({required this.delegate, required super.child});
  final _ProseDelegate delegate;
  @override
  RenderProxyBox createRenderObject(BuildContext context) => _RestoreBox(delegate);
}

class _RestoreBox extends RenderProxyBox {
  _RestoreBox(this.delegate);
  final _ProseDelegate delegate;
  @override
  void performLayout() {
    super.performLayout();
    delegate.paragraph = child! as RenderParagraph;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    delegate.paintPending(context, offset);
    super.paint(context, offset);
  }
}

/// Scrollable concatenates selected children without delimiters. Track selected
/// rows by logical order, independent of drag direction and reverse slivers.
class TranscriptSelection {
  final _selected = <_MessageDelegate>{};
  Widget row(int index, Widget child) => ReplySelectionScope(group: this, index: index, child: child);
}

/// A stable selection target for the transcript. Adding a new
/// paragraph must not replay an earlier drag at its old viewport position.
class ReplySelectionScope extends StatefulWidget {
  const ReplySelectionScope({required this.child, this.group, this.index = 0, super.key});
  final TranscriptSelection? group;
  final int index;
  final Widget child;
  @override
  State<ReplySelectionScope> createState() => _ReplySelectionScopeState();
}

class _ReplySelectionScopeState extends State<ReplySelectionScope> with AutomaticKeepAliveClientMixin {
  late final _delegate = _MessageDelegate()..addListener(_changed);

  @override
  bool get wantKeepAlive => widget.group != null && _delegate.value.hasSelection;

  void _changed() {
    final selected = widget.group?._selected;
    if (selected == null) return;
    if (wantKeepAlive ? selected.add(_delegate) : selected.remove(_delegate)) updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    _delegate.group = widget.group;
    _delegate.index = widget.index;
    return SelectionContainer.maybeOf(context) == null
        ? widget.child
        : SelectionContainer(delegate: _delegate, child: widget.child);
  }

  @override
  void dispose() {
    widget.group?._selected.remove(_delegate);
    _delegate.dispose();
    super.dispose();
  }
}

class _MessageDelegate extends StaticSelectionContainerDelegate {
  TranscriptSelection? group;
  late int index;

  // An edge on the first character can also leave a collapsed selection in
  // the preceding row. It contributes neither text nor a separator.
  bool get _hasText => super.getSelectedContent()?.plainText.isNotEmpty == true;

  @override
  SelectedContent? getSelectedContent() {
    final data = super.getSelectedContent();
    if (data == null ||
        data.plainText.isEmpty ||
        group?._selected.any((row) => row.index < index && row._hasText) != true) {
      return data;
    }
    return SelectedContent(plainText: '\n\n${data.plainText}');
  }

  @override
  void didChangeSelectables() {
    if (value.hasSelection && currentSelectionStartIndex >= 0 && currentSelectionEndIndex >= 0) {
      didReceiveSelectionBoundaryEvents();
    }
    super.didChangeSelectables();
  }
}
