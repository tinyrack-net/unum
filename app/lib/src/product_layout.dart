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
