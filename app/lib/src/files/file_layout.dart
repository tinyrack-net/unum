import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../widgets.dart' show pageMaxWidth;

enum FileGridDensity { small, medium, large }

/// Layout and pinch anchoring use the same gutter as the rendered rows.
class FileTimelineLayout {
  FileTimelineLayout(
    double viewportWidth, {
    required this.grid,
    required FileGridDensity density,
    required double overlay,
  }) {
    final inset = TRPaneHeader.inlineInsetFor(viewportWidth);
    final width = (viewportWidth - 2 * inset).clamp(0.0, pageMaxWidth);
    final normal = ((width + gutter) ~/ (TRMeasurements.measureSm + gutter)).clamp(1, 8);
    columns = !grid
        ? 1
        : switch (density) {
            FileGridDensity.small => normal + (normal + 1) ~/ 2,
            FileGridDensity.medium => normal,
            FileGridDensity.large => (normal * 2 ~/ 3).clamp(1, normal),
          };
    padding = EdgeInsets.fromLTRB(inset, overlay + TRLayoutGap.pageBlock, inset, TRLayoutGap.pageBlock);
  }

  static const gutter = TRLayoutGap.group;
  final bool grid;
  late final int columns;
  late final EdgeInsets padding;

  static double anchorFor(double tileTop, double viewportHeight) =>
      ((tileTop - gutter) / viewportHeight).clamp(0.0, 1.0);

  static const headingInset = EdgeInsets.only(top: TRLayoutGap.section);
  EdgeInsets get rowInset => EdgeInsets.only(top: grid ? gutter : TRSpacing.extraSmall);
  EdgeInsets get beforeAnchor => padding.copyWith(bottom: 0);
  EdgeInsets get afterAnchor => padding.copyWith(top: 0);
}

/// Fixed-extent lazy strips share one zero-based selection coordinate system.
class FileStripLayout {
  const FileStripLayout._(this.extent);
  static const tilePadding = EdgeInsets.all(TRSpacing.extraSmall);
  static const filmstrip = FileStripLayout._(TRSpacing.fourExtraLarge + 2 * TRSpacing.extraSmall);
  static const pdfVertical = FileStripLayout._(TRMeasurements.measureSm + TRSpacing.twoExtraLarge);
  static const pdfHorizontal = FileStripLayout._(TRMeasurements.measureXs + TRSpacing.extraLarge);
  static const pagePadding = EdgeInsets.all(TRSpacing.small);
  final double extent;

  double centeredOffset({required int index, required int count, required double viewport}) {
    final total = extent * count;
    final visible = viewport.clamp(0.0, total);
    return ((index + .5) * extent - visible / 2).clamp(0.0, total - visible);
  }
}

abstract final class FileDocumentLayout {
  static const thumbnailPadding = EdgeInsets.all(TRSpacing.medium);
  static const cellPadding = EdgeInsets.all(TRSpacing.extraSmall);
  static const lineInsets = EdgeInsets.symmetric(horizontal: TRLayoutGap.pageInset);
  static EdgeInsets activeLineInsets(double overlay) =>
      lineInsets.copyWith(top: overlay, bottom: TRLayoutGap.pageInset);
}
