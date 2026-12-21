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
  factory TranscriptDelegate(List<Widget> rows, List<TranscriptExtent> extents) {
    assert(rows.length == extents.length);
    return TranscriptDelegate._(rows, _Suffix(extents));
  }

  TranscriptDelegate._(List<Widget> rows, this._suffix)
    : super(
        (_, index) => _Measure(delegate: _suffix, index: index, child: rows[index]),
        childCount: rows.length,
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
  _Suffix(this.extents) : _tail = extents.length;
  final List<TranscriptExtent> extents;
  int _tail;
  double _remaining = 0;

  void _measure(int index, double height) {
    final extent = extents[index];
    if (index >= _tail) _remaining += height - extent.height;
    extent.height = height;
  }

  double after(int lastIndex) {
    // Move the suffix boundary by the rows crossed, not the whole history.
    while (_tail > lastIndex + 1) {
      _remaining += extents[--_tail].height;
    }
    while (_tail < lastIndex + 1) {
      _remaining -= extents[_tail++].height;
    }
    return _tail == extents.length || _remaining < 0 ? 0 : _remaining;
  }
}

class _Measure extends SingleChildRenderObjectWidget {
  const _Measure({required this.delegate, required this.index, required super.child});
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
