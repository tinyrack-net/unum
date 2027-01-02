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
  'house': LucideIcons.house,
  'shopping': LucideIcons.shoppingCart,
  'car': LucideIcons.car,
  'mail': LucideIcons.mail,
  'bell': LucideIcons.bell,
  'camera': LucideIcons.camera,
  'map': LucideIcons.map,
  'globe': LucideIcons.globe,
  'cloud': LucideIcons.cloud,
  'folder': LucideIcons.folder,
  'lock': LucideIcons.lock,
  'lightbulb': LucideIcons.lightbulb,
  'gamepad': LucideIcons.gamepad2,
  'utensils': LucideIcons.utensils,
  'pet': LucideIcons.pawPrint,
  'moon': LucideIcons.moon,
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
      dimension: ProductLayout.capsuleMark(large: large),
      child: Icon(
        capsuleIcon(icon),
        color: tint,
        size: ProductLayout.capsuleGlyph(large: large),
      ),
    ),
  );
}

class _CapsuleGrid extends StatelessWidget {
  const _CapsuleGrid({
    super.key,
    this.items,
    this.listView = false,
    required this.options,
    required this.open,
  });
  final bool listView;
  final List<CapsuleSummary>? items;
  final Widget Function(CapsuleSummary) options;
  final ValueChanged<CapsuleSummary>? open;
  VoidCallback? _activate(BuildContext context, CapsuleSummary item) {
    if (open == null) return null;
    if (!item.hasView || !item.runAllowed) return () => context.go(Routes.capsule(item.id));
    return () => open!(item);
  }

  String? _status(BuildContext context, CapsuleSummary item) {
    final l = context.l10n;
    if (!item.runAllowed) return l.statusBlocked;
    if (!item.hasView) return null;
    if (item.hasBrowser && !item.browser) return l.capsuleLibraryReview;
    return null;
  }

  TRNavigationRow _row(BuildContext context, CapsuleSummary? item) {
    if (item == null) {
      return TRNavigationRow(
        disclosure: false,
        leading: LoadingSlot(capsuleMark(context, '', '', '')),
        label: const LoadingLine(.55),
        description: const LoadingLine(.8),
        trailing: loadingMenu,
      );
    }
    final detail = [?_status(context, item), if (item.description.isNotEmpty) item.description].join(' · ');
    return TRNavigationRow(
      leading: capsuleMark(context, item.icon, item.color, item.id),
      label: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      description: detail.isEmpty ? null : Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: options(item),
      disclosure: false,
      enabled: open != null,
      onPressed: _activate(context, item),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (listView) {
      const size = 5;
      final entries = items;
      if (entries == null) return TRSettingsGroup(children: List.generate(size, (_) => _row(context, null)));
      return SliverList.builder(
        itemCount: (entries.length + size - 1) ~/ size,
        itemBuilder: (context, index) => Padding(
          padding: index == 0 ? EdgeInsets.zero : EdgeInsets.only(top: AppGap.of(context).pageGroup),
          child: TRSettingsGroup(
            children: [for (final item in entries.skip(index * size).take(size)) _row(context, item)],
          ),
        ),
      );
    }
    return (items == null ? TRPreviewGrid.new : TRPreviewGrid.sliver)(
      itemCount: items?.length,
      itemBuilder: (context, index) {
        final item = items?[index];
        if (item == null) {
          return TRCard(
            padding: TRCardPadding.md,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: AppGap.of(context).inline,
              children: [LoadingLine(.3), LoadingLine(.65), LoadingLine(.9)],
            ),
          );
        }
        final activate = _activate(context, item);
        final status = _status(context, item);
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
                  hint: [
                    ?status,
                    item.hasView && item.runAllowed
                        ? context.l10n.capsuleOpen
                        : context.l10n.capsuleLibraryDetails,
                  ].join(' · '),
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
                            spacing: AppGap.of(context).inline,
                            children: [
                              capsuleMark(context, item.icon, item.color, item.id, large: !small),
                              Flexible(
                                flex: 2,
                                child: AppText.label(
                                  item.title,
                                  weight: TRTextWeight.strong,
                                  align: TRTextAlign.center,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (item.description.isNotEmpty)
                                Flexible(
                                  flex: 2,
                                  child: AppText.support(
                                    item.description,
                                    align: TRTextAlign.center,
                                    maxLines: 1,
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
            PositionedDirectional(
              top: ProductLayout.capsuleBadgeInset,
              start: ProductLayout.capsuleBadgeInset,
              end: ProductLayout.capsuleBadgeInset,
              child: Row(
                children: [
                  Expanded(
                    child: status == null
                        ? const SizedBox.shrink()
                        : ExcludeSemantics(
                            child: IgnorePointer(
                              child: Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: TRBadge(
                                  uiSize: TRVisualSize.sm,
                                  variant: !item.runAllowed
                                      ? TRStatusVariant.danger
                                      : TRStatusVariant.warning,
                                  child: Text(status, maxLines: 1, overflow: TextOverflow.ellipsis),
                                ),
                              ),
                            ),
                          ),
                  ),
                  options(item),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
