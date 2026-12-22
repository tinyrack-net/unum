part of 'capsules_page.dart';

const _marks = <String, IconData>{
  'blocks': LucideIcons.blocks,
  'wallet': LucideIcons.wallet,
  'book': LucideIcons.bookOpen,
  'dumbbell': LucideIcons.dumbbell,
  'timer': LucideIcons.timer,
  'sprout': LucideIcons.sprout,
  'chart': LucideIcons.chartColumn,
  'calendar': LucideIcons.calendar,
  'check': LucideIcons.check,
  'heart': LucideIcons.heart,
  'music': LucideIcons.music,
  'coffee': LucideIcons.coffee,
  'briefcase': LucideIcons.briefcase,
  'plane': LucideIcons.plane,
  'code': LucideIcons.code,
  'star': LucideIcons.star,
};
final capsuleIcons = _marks.keys.toList(growable: false);
IconData capsuleIcon(String key) => _marks[key] ?? LucideIcons.blocks;
const capsuleColors = ['blue', 'indigo', 'violet', 'pink', 'red', 'orange', 'emerald', 'teal'];
Color capsuleColor(BuildContext context, String key, String id) {
  final index = capsuleColors.indexOf(key);
  final i = index < 0 ? id.codeUnits.fold<int>(0, (v, c) => (v * 31 + c) % capsuleColors.length) : index;
  final colors = context.tinyrackTheme;
  // Identity accents inherit contrast and lightness from the current theme.
  final base = [
    colors.infoForeground,
    colors.infoForeground,
    colors.infoForeground,
    colors.dangerForeground,
    colors.dangerForeground,
    colors.warningForeground,
    colors.successForeground,
    colors.successForeground,
  ][i];
  return HSLColor.fromColor(base).withHue(const <double>[213, 239, 268, 331, 355, 27, 151, 178][i]).toColor();
}

Widget capsuleMark(BuildContext context, String icon, String color, String id, {bool large = false}) {
  final tint = capsuleColor(context, color, id);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: HSLColor.fromColor(context.tinyrackTheme.infoSurface)
          .withHue(HSLColor.fromColor(tint).hue)
          .toColor(),
      borderRadius: BorderRadius.all(large ? TRRadii.extraLarge : TRRadii.large),
    ),
    child: SizedBox.square(
      dimension: large ? TRSpacing.threeExtraLarge : TRSpacing.twoExtraLarge,
      child: Icon(capsuleIcon(icon), color: tint, size: large ? TRSpacing.extraLarge : TRSpacing.large),
    ),
  );
}

class _CapsuleGrid extends StatelessWidget {
  const _CapsuleGrid({this.items, required this.options, required this.open});
  final List<PodSummary>? items;
  final Widget Function(PodSummary) options;
  final ValueChanged<PodSummary>? open;
  @override
  Widget build(BuildContext context) => TRPreviewGrid(
    itemCount: items?.length,
    itemBuilder: (context, index) {
      final item = items?[index];
      if (item == null) {
        return const TRCard(
          padding: TRCardPadding.md,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: TRSpacing.small,
            children: [LoadingLine(.3), LoadingLine(.65), LoadingLine(.9)],
          ),
        );
      }
      final activate = open == null ? null : () => open!(item);
      // The menu is a sibling, never a descendant of the launch target.
      return Stack(
        fit: StackFit.expand,
        children: [
          FocusableActionDetector(
            enabled: activate != null,
            mouseCursor: SystemMouseCursors.click,
            actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => activate?.call())},
            child: Builder(
              builder: (context) => Semantics(
                button: true,
                label: item.title,
                hint: item.hasView ? null : context.l10n.capsuleAutomation,
                excludeSemantics: true,
                onTap: activate,
                child: TRPressTarget(
                  onTap: activate,
                  child: TRCard(
                    semanticContainer: false,
                    focused: Focus.of(context).hasFocus,
                    padding: TRCardPadding.md,
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final small = box.maxHeight < TRMeasurements.measureSm;
                        return Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          spacing: TRSpacing.small,
                          children: [
                            capsuleMark(context, item.icon, item.color, item.id, large: !small),
                            Flexible(
                              flex: 2,
                              child: TRText(
                                item.title,
                                variant: TRTextVariant.label,
                                weight: TRTextWeight.strong,
                                align: TRTextAlign.center,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (item.description.isNotEmpty)
                              Flexible(
                                flex: 2,
                                child: TRText(
                                  item.description,
                                  variant: TRTextVariant.bodySm,
                                  color: TRTextColor.muted,
                                  align: TRTextAlign.center,
                                  maxLines: small ? 1 : 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
          Align(alignment: AlignmentDirectional.topEnd, child: options(item)),
          if (!item.hasView)
            ExcludeSemantics(
              child: IgnorePointer(
                child: Align(
                  alignment: AlignmentDirectional.topStart,
                  child: Padding(
                    padding: const EdgeInsets.all(TRSpacing.small),
                    child: TRBadge(uiSize: TRUiSize.sm, child: Text(context.l10n.capsuleAutomation)),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}
