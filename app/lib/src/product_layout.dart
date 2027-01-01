import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Product-specific geometry, independent of ordinary content gaps.
abstract final class ProductLayout {
  static const authInset = TRSpacing.twoExtraLarge;
  static const brandSize = TRSpacing.twoExtraLarge;
  static const stepIndicator = TRSpacing.extraSmall;
  static const loginCodeTracking = TRSpacing.extraSmall;
  static const documentSplitMinWidth = TRMeasurements.splitPaneMinExtent * 2 + TRSpacing.large;

  static double capsuleMark({required bool large}) =>
      large ? TRSpacing.threeExtraLarge : TRSpacing.twoExtraLarge;
  static double capsuleGlyph({required bool large}) => large ? TRSpacing.extraLarge : TRSpacing.large;
  static const capsuleBadgeInset = TRSpacing.small;

  static const demoTriggerWidth = TRSpacing.extraLarge;
  static const demoLauncherInset = TRSpacing.small;
}

/// Product gap roles resolve at the point of layout. Viewport thresholds,
/// outer page rails and document coordinates stay independent of control size.
final class AppGap {
  const AppGap._(this._scale);
  final TRResolvedSpacing _scale;
  static AppGap of(BuildContext context) => AppGap._(TRSpacing.of(context));
  double get toolbar => _scale.xs;
  double get caption => _scale.xs;
  double get inline => _scale.sm;
  double get action => _scale.sm;
  double get heading => _scale.sm;
  double get group => _scale.md;
  double get section => _scale.lg;
  double get surface => _scale.lg;
  double get feature => _scale.xl;
  double get pageGroup => _scale.xl;
}
