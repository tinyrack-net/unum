import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';

/// A lazy view of the viewer’s own document. PdfPageView cancels pending
/// renders and releases its image when a tile leaves the list's cache.
class PdfThumbnails extends StatefulWidget {
  const PdfThumbnails({
    required this.document,
    required this.page,
    required this.go,
    required this.axis,
    super.key,
  });
  final PdfDocument document;
  final int page;
  final ValueChanged<int> go;
  final Axis axis;

  @override
  State<PdfThumbnails> createState() => _PdfThumbnailsState();
}

class _PdfThumbnailsState extends State<PdfThumbnails> {
  ScrollController? scroll;
  (int, Axis, double)? revealed;

  @override
  void dispose() {
    scroll?.dispose();
    super.dispose();
  }

  static const _maxEdge = TRMeasurements.measureLg;

  // Cap physical pixels independently of device scale and PDF page dimensions.
  static Size _rasterSize(Size available, PdfPage page, PdfPageRotation? _) {
    final size = Size(page.width, page.height);
    if (!size.isFinite || size.isEmpty) return Size.zero;
    final scale = math.min(
      _maxEdge / size.longestSide,
      math.min(available.width / size.width, available.height / size.height),
    );
    final scaled = size * scale;
    // PDFium needs positive integer raster dimensions even for extreme aspect ratios.
    final pixelWidth = scaled.width.ceilToDouble();
    final pixelHeight = scaled.height.ceilToDouble();
    return Size(pixelWidth, pixelHeight);
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.axis == Axis.vertical;
    final extent = vertical
        ? TRMeasurements.measureSm + TRSpacing.twoExtraLarge
        : TRMeasurements.measureXs + TRSpacing.extraLarge;
    final count = widget.document.pages.length;
    return SizedBox(
      width: vertical ? TRMeasurements.measureSm : null,
      height: vertical ? null : TRMeasurements.measureSm,
      child: LayoutBuilder(
        builder: (context, box) {
          final viewport = vertical ? box.maxHeight : box.maxWidth;
          final offset = ((widget.page - .5) * extent - viewport / 2)
              .clamp(0.0, math.max(0.0, count * extent - viewport))
              .toDouble();
          final controller = scroll ??= ScrollController(
            initialScrollOffset: offset,
            keepScrollOffset: false,
          );
          // Follow page changes, not every scroll/zoom notification: users can
          // browse distant thumbnails without the list snapping back.
          final target = (widget.page, widget.axis, viewport);
          if (revealed != target) {
            revealed = target;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && revealed == target && controller.hasClients && controller.offset != offset) {
                controller.jumpTo(offset);
              }
            });
          }
          return Semantics(
            container: true,
            label: context.l10n.viewerPageThumbnails,
            child: ListView.builder(
              controller: controller,
              scrollDirection: widget.axis,
              padding: EdgeInsets.zero,
              itemExtent: extent,
              itemCount: count,
              addAutomaticKeepAlives: false,
              scrollCacheExtent: ScrollCacheExtent.pixels(extent),
              itemBuilder: (context, index) => _tile(context, index + 1),
            ),
          );
        },
      ),
    );
  }

  Widget _tile(BuildContext context, int number) {
    final selected = number == widget.page;
    final colors = context.tinyrackTheme;
    return Padding(
      padding: const EdgeInsets.all(TRSpacing.extraSmall),
      child: Semantics(
        button: true,
        selected: selected,
        child: TRPressTarget(
          onTap: () => widget.go(number),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surfaceMuted,
              borderRadius: const BorderRadius.all(TRRadii.medium),
              border: Border.all(
                color: selected ? colors.primary : colors.border,
                width: selected ? TRControlMetrics.accentWidth : TRControlMetrics.borderWidth,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(TRSpacing.small),
              child: Column(
                children: [
                  Expanded(
                    child: PdfPageView(
                      document: widget.document,
                      pageNumber: number,
                      pageSizeCallback: _rasterSize,
                      decoration: BoxDecoration(color: colors.surface),
                    ),
                  ),
                  const SizedBox(height: TRSpacing.extraSmall),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: TRText('$number', variant: TRTextVariant.label, maxLines: 1),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
