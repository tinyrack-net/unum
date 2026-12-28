import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A hint until the row has been laid out. Owned by the transcript, not by
/// the disposable list child, so recycling never loses the last measurement.
class TranscriptExtent {
  TranscriptExtent(this.height);
  double height;
}

/// The sliver already knows the exact offset through the last laid-out row.
/// Only add the remaining rows, never extrapolate from the current viewport.
class TranscriptDelegate extends SliverChildBuilderDelegate {
  factory TranscriptDelegate({
    required Widget Function(int) builder,
    required List<TranscriptExtent> extents,
    required Map<int, Key> rowKeys,
    required int split,
    bool reverse = false,
    int? prompt,
    TranscriptExtent? page,
    void Function(TranscriptExtent row, double delta)? onReverseResize,
  }) {
    int source(int index) => reverse ? split - index - 1 : split + index;
    final count = reverse ? split : extents.length - split;
    // Each sliver owns a separate, zero-based index space around the center.
    final indices = <Key, int>{for (var i = 0; i < count; i++) ?rowKeys[source(i)]: i};
    return TranscriptDelegate._(
      (index) => rowKeys[source(index)],
      (key) => indices[key],
      (index) => builder(source(index)),
      _Suffix(count, (index) => extents[source(index)], (index, delta) {
        if (page != null && prompt != null && source(index) >= prompt) page.height += delta;
        if (reverse) onReverseResize?.call(extents[source(index)], delta);
      }),
    );
  }

  TranscriptDelegate._(
    Key? Function(int) keyAt,
    int? Function(Key) indexOf,
    Widget Function(int) builder,
    this._suffix,
  ) : super(
        (_, index) => _Measure(key: keyAt(index), delegate: _suffix, index: index, child: builder(index)),
        findChildIndexCallback: indexOf,
        childCount: _suffix.count,
      );

  final _Suffix _suffix;

  @override
  double estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) => trailingScrollOffset + _suffix.after(lastIndex);
}

class _Suffix {
  _Suffix(this.count, this.extentAt, this.changed) : _tail = count;
  final int count;
  final TranscriptExtent Function(int) extentAt;
  final void Function(int, double) changed;
  int _tail;
  double _remaining = 0;

  void _measure(int index, double height) {
    final extent = extentAt(index);
    final delta = height - extent.height;
    if (delta == 0) return;
    changed(index, delta);
    if (index >= _tail) _remaining += delta;
    extent.height = height;
  }

  double after(int lastIndex) {
    // Move the suffix boundary by the rows crossed, not the whole history.
    while (_tail > lastIndex + 1) {
      _remaining += extentAt(--_tail).height;
    }
    while (_tail < lastIndex + 1) {
      _remaining -= extentAt(_tail++).height;
    }
    return _tail == count || _remaining < 0 ? 0 : _remaining;
  }
}

class _Measure extends SingleChildRenderObjectWidget {
  const _Measure({super.key, required this.delegate, required this.index, required super.child});
  final _Suffix delegate;
  final int index;

  @override
  _MeasureBox createRenderObject(BuildContext context) => _MeasureBox(delegate, index);

  @override
  void updateRenderObject(BuildContext context, _MeasureBox renderObject) {
    renderObject
      ..delegate = delegate
      ..index = index
      ..markNeedsLayout();
  }
}

class _MeasureBox extends RenderProxyBox {
  _MeasureBox(this.delegate, this.index);
  _Suffix delegate;
  int index;

  @override
  void performLayout() {
    super.performLayout();
    delegate._measure(index, size.height);
  }
}
