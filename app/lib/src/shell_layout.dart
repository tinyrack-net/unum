import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'control_sizes.dart';

/// Geometry specific to Unum's navigation, overlays and simulated OS chrome.
abstract final class ShellLayout {
  // Keep the first transcript row clear without moving it on reconnect.
  static const statusGap = TRLayoutGap.action;
  static TRUiSize statusSize(BuildContext context) => UnumSize.secondary(context);
  static double statusLane(BuildContext context) =>
      TRControlMetrics.heightOf(statusSize(context)) + statusGap * 2;

  static const resizeHandle = TRSpacing.small;
  static const resizeOutline = TRSpacing.threeExtraSmall;

  static double entryTravel({required bool mobile}) =>
      mobile ? TRSpacing.fourExtraLarge : TRSpacing.threeExtraLarge;

  // The standalone loading list has no footer to separate from its last row.
  static EdgeInsets collectionInsets(
    double available,
    double limit,
    EdgeInsets insets, {
    required bool footer,
  }) {
    final side = ((available - limit) / 2).clamp(insets.left, double.infinity);
    return insets.copyWith(left: side, right: side, bottom: footer ? 0 : null);
  }

  static const sidebarFooter = EdgeInsets.all(TRSpacing.medium);
  static EdgeInsets sidebarBody(BuildContext context, {required bool hasFooter}) => sidebarFooter.copyWith(
    top: TRFloatingPane.topInsetOf(context) + sidebarFooter.top,
    bottom: hasFooter ? null : 0,
  );
  static const projectChildren = EdgeInsetsDirectional.only(start: TRSpacing.large);
  static const activitySlot = TRControlMetrics.compactIcon;
  static const activityDot = TRSpacing.small;

  // Allow a standard dialog column plus a shortcut rail and its gap.
  static const breadcrumbChevron = TRSpacing.medium;

  // AppKit's unified toolbar extends through x=79 pt on macOS 27. Keep the
  // first control at the same window coordinate across pane widths.
  static double macLeadingSpace(double paneWidth) =>
      TRSpacing.fourExtraLarge + TRSpacing.extraLarge - TRPaneHeader.inlineInsetFor(paneWidth);

  static const previewStatusInset = TRSpacing.large;
  static const previewGestureBottom = TRSpacing.small;
}
