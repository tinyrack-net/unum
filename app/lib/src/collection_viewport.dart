import 'product_layout.dart' show AppGap;

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'shell_layout.dart';

/// A single native scroll position across previews and the continuation action.
/// Count real children only: Flutter can compute the thumb from the actual grid
/// extent rather than a guessed number of placeholders. Do not consume scroll
/// notifications: both the floating header and platform scrollbar need them.
class CollectionViewport extends StatefulWidget {
  const CollectionViewport({
    required this.sliver,
    required this.insets,
    required this.maxWidth,
    this.footer,
    this.next,
    super.key,
  });

  final Widget sliver;
  final EdgeInsets insets;
  final double maxWidth;
  final Widget? footer;
  final VoidCallback? next;

  @override
  State<CollectionViewport> createState() => _CollectionViewportState();
}

class _CollectionViewportState extends State<CollectionViewport> {
  final _scroll = ScrollController(keepScrollOffset: false);
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final padding = ShellLayout.collectionInsets(
        constraints.maxWidth,
        widget.maxWidth,
        widget.insets,
        footer: widget.footer != null,
      );
      return CollectionContinuation(
        next: widget.next,
        controller: _scroll,
        child: CustomScrollView(
          controller: _scroll,
          slivers: [
            SliverPadding(padding: padding, sliver: widget.sliver),
            if (widget.footer case final child?)
              SliverPadding(
                padding: padding.copyWith(top: AppGap.of(context).pageGroup, bottom: TRLayoutGap.pageBlock),
                sliver: SliverToBoxAdapter(child: child),
              ),
          ],
        ),
      );
    },
  );
}

/// Shared admission rule for all collection layouts, including custom ones
/// with a pinch anchor, search commands or a fixed-extent directory.
class CollectionContinuation extends StatelessWidget {
  const CollectionContinuation({super.key, required this.controller, this.next, required this.child});
  final ScrollController controller;
  final VoidCallback? next;
  final Widget child;
  @override
  Widget build(BuildContext context) => NotificationListener<ScrollUpdateNotification>(
    onNotification: (event) {
      // Never chain requests on layout, resize or overscroll. Keep the
      // explicit continuation for short pages and keyboard-only users.
      final m = event.metrics;
      if (event.depth == 0 &&
          m.axis == Axis.vertical &&
          (event.scrollDelta ?? 0) > 0 &&
          !m.outOfRange &&
          m.extentAfter < m.viewportDimension * .5) {
        next?.call();
      }
      return false;
    },
    child: ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: TRScrollArea.forScrollable(controller: controller, child: child),
    ),
  );
}
