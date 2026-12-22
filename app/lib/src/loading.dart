import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'l10n/localization.dart';

/// One announcement per pending region, no focus targets or fake actions.
class LoadingRegion extends StatelessWidget {
  const LoadingRegion({required this.child, super.key});
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: context.l10n.homeLoadingPage,
    excludeSemantics: true,
    child: ExcludeFocus(child: IgnorePointer(child: child)),
  );
}

/// Use the surrounding label's actual line box, including text scaling.
class LoadingLine extends StatelessWidget {
  const LoadingLine(this.fraction, {super.key});
  final double fraction;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      const SizedBox(width: double.infinity, child: Text(' ')),
      Positioned.fill(
        child: FractionallySizedBox(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: fraction,
          child: const Align(alignment: AlignmentDirectional.centerStart, child: TRSkeleton()),
        ),
      ),
    ],
  );
}

/// Occupy the exact footprint of a non-interactive control, including its
/// density-dependent size. Only use with stateless, empty layout samples.
class LoadingSlot extends StatelessWidget {
  const LoadingSlot(this.sample, {super.key});
  final Widget sample;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Visibility(
        visible: false,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        child: sample,
      ),
      const Positioned.fill(child: TRSkeleton(shape: TRSkeletonShape.rectangle)),
    ],
  );
}

class LoadingField extends StatelessWidget {
  const LoadingField({this.label, this.lines = 1, super.key});
  final String? label;
  final int lines;

  @override
  Widget build(BuildContext context) {
    final size = TRUiDensityScope.resolveSize(context, null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: TRSpacing.small,
      children: [
        if (label != null) TRText(label!, variant: TRTextVariant.label),
        SizedBox(
          height: TRControlMetrics.multilineHeightOf(size, lines),
          child: const TRSkeleton(shape: TRSkeletonShape.rectangle),
        ),
      ],
    );
  }
}

const loadingSwitch = LoadingSlot(TRSwitch());
const loadingMenu = LoadingAction();

/// A skeleton for a square action, without instantiating an unlabeled control.
class LoadingAction extends StatelessWidget {
  const LoadingAction({this.uiSize, super.key});
  final TRUiSize? uiSize;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: TRControlMetrics.heightOf(TRUiDensityScope.resolveSize(context, uiSize)),
    child: const TRSkeleton(shape: TRSkeletonShape.rectangle),
  );
}

/// Settings rows with an identity, status badge and secondary metadata.
class LoadingIdentities extends StatelessWidget {
  const LoadingIdentities({
    required this.icon,
    this.actions = const [loadingMenu],
    this.count = 2,
    super.key,
  });
  final Widget icon;
  final List<Widget> actions;
  final int count;

  @override
  Widget build(BuildContext context) => TRSettingsForm(
    children: [
      for (var i = 0; i < count; i++)
        Row(
          spacing: TRSpacing.medium,
          children: [
            icon,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.extraSmall,
                children: [
                  Row(
                    spacing: TRSpacing.small,
                    children: [
                      Expanded(flex: 2, child: LoadingLine(i.isEven ? .65 : .85)),
                      const Expanded(child: LoadingLine(.8)),
                    ],
                  ),
                  LoadingLine(i.isEven ? .88 : .65),
                ],
              ),
            ),
            ...actions,
          ],
        ),
    ],
  );
}

/// Use the same navigation surface (including its density and description
/// typography) as the interactive list. Widths are stable across rebuilds.
class LoadingRows extends StatelessWidget {
  const LoadingRows({
    this.alignToControl = false,
    this.disclosure = true,
    this.leading,
    this.trailing,
    this.description = false,
    this.divided = false,
    this.settings = false,
    this.widths = const [.58, .38, .69],
    super.key,
  });
  final bool alignToControl, disclosure;
  final Widget? leading, trailing;
  final bool description;
  final List<double> widths;
  final bool divided, settings;

  @override
  Widget build(BuildContext context) {
    final rows = <TRNavigationRow>[
      for (final width in widths)
        TRNavigationRow(
          alignToControl: alignToControl,
          disclosure: disclosure,
          leading: leading,
          label: LoadingLine(width),
          description: description ? LoadingLine(1 - width / 2) : null,
          trailing: trailing,
        ),
    ];
    if (settings) return TRSettingsGroup(children: rows);
    return divided ? TRDividedRows(children: rows) : TRNavigationGroup(children: rows);
  }
}
