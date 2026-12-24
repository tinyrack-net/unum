import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Preserve a visible destination when a refresh inserts rows above it. The
/// range and item extent come from the prototype sliver, not a guessed height.
/// Correct during layout so there is no jumpTo, canceled fling or painted jump.
class SidebarAnchor extends SingleChildRenderObjectWidget {
  const SidebarAnchor({
    super.key,
    required this.count,
    required this.idAt,
    required this.indexOf,
    required SliverPrototypeExtentList sliver,
  }) : super(child: sliver);

  final int count;
  final String Function(int index) idAt;
  final int? Function(String id) indexOf;

  @override
  RenderProxySliver createRenderObject(BuildContext context) => _AnchorSliver(this);

  @override
  void updateRenderObject(BuildContext context, covariant RenderProxySliver renderObject) {
    (renderObject as _AnchorSliver).update(this);
  }
}

class _AnchorSliver extends RenderProxySliver {
  _AnchorSliver(this._rows);
  SidebarAnchor _rows;
  ({String id, int index, double before})? _anchor;
  bool _changed = false;

  void update(SidebarAnchor rows) {
    _rows = rows;
    _changed = true;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    final old = _anchor;
    _anchor = null;
    if (geometry!.scrollOffsetCorrection != null) return;
    final extent = geometry!.scrollExtent / _rows.count;
    final before = constraints.precedingScrollExtent;
    if (_changed && old != null) {
      _changed = false;
      final next = _rows.indexOf(old.id);
      if (next != null) {
        final delta = before - old.before + (next - old.index) * extent;
        if (delta.abs() > .01) {
          geometry = SliverGeometry(scrollOffsetCorrection: delta);
          return;
        }
      }
    }
    _changed = false;
    // Leave the heading and the beginning of each scope free to show new rows.
    if (geometry!.visible && constraints.scrollOffset >= extent && extent > 0) {
      final i = (constraints.scrollOffset / extent).floor();
      if (i < _rows.count) _anchor = (id: _rows.idAt(i), index: i, before: before);
    }
  }
}
