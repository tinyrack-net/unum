import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../shell_layout.dart';

/// Shared geometry for transcript rows, their placeholders and scroll estimates.
abstract final class ChatLayout {
  static EdgeInsets transcriptInsets(BuildContext context, {double? top, required double bottom}) =>
      EdgeInsets.only(
        top: top == null ? ShellLayout.statusLane(context) : top + ShellLayout.statusLane(context),
        bottom: bottom + TRLayoutGap.pageBlock,
      );

  static const withinTurnGap = TRSpacing.small;
  static const betweenTurnsGap = TRSpacing.twoExtraLarge;
  static const taskOrRequestGap = TRSpacing.large;
  static const historyControlGap = TRSpacing.large;

  // Estimates only: layout replaces these with measured row extents.
  static const estimatedRowOverhead = TRSpacing.twoExtraLarge;
  static const estimatedReplyExtra = TRSpacing.extraSmall;

  /// Marks a chat that departs from its agent's defaults.
  static const setupMark = TRSpacing.small;
  static const setupMarkInset = TRSpacing.extraSmall;

  static const composerFadeExtent = TRSpacing.threeExtraLarge;
  static const attachmentGridGap = TRSpacing.small;
  static const elapsedColumnWidth = TRSpacing.fourExtraLarge;
  static const welcomeIconSize = TRSpacing.extraLarge;

  static double listIndent({required bool compact}) => compact ? TRSpacing.large : TRSpacing.extraLarge;
  static const quoteInsets = EdgeInsets.symmetric(horizontal: TRSpacing.medium, vertical: TRSpacing.small);
  static EdgeInsets tableCellInsets({required bool compact}) => EdgeInsets.symmetric(
    horizontal: compact ? TRSpacing.small : TRSpacing.medium,
    vertical: TRSpacing.small,
  );
}
