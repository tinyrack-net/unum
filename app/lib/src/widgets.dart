import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;

import 'l10n/localization.dart';
import 'loading.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Classify the full viewport above the navigator, including its overlays.
class AppDensity extends StatelessWidget {
  const AppDensity({required this.child, super.key});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final width = TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width);
    final phone = width == TRAdaptiveWidthClass.compact;
    return TRUiDensityScope(
      density: phone ? TRUiDensity.comfortable : TRUiDensity.standard,
      controlSize: phone ? null : TRUiSize.lg,
      child: TRAdaptiveActions(child: child),
    );
  }
}

/// Keep secondary actions small on desktop without shrinking phone tap targets.
TRUiSize secondaryActionSize(BuildContext context) =>
    TRUiDensityScope.of(context) == TRUiDensity.comfortable ? TRUiSize.xl : TRUiSize.sm;

/// Nested routes keep their parent mounted. Refresh its data, not its form,
/// filters or scroll position, when the user returns from a child.
mixin ReloadOnReturn<T extends StatefulWidget> on State<T> {
  bool? _current;
  void reload();
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final previous = _current;
    _current = ModalRoute.isCurrentOf(context);
    if (previous == false && _current == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _current == true) reload();
      });
    }
  }
}

/// Shared desktop limit for the workspace, excluding its horizontal insets.
const double pageMaxWidth = TRMeasurements.pageWidth;

/// Keep the form anchored while the keyboard changes the available height.
class AuthScaffold extends StatelessWidget {
  const AuthScaffold({
    required this.title,
    required this.description,
    this.loading = false,
    required this.fields,
    required this.actions,
    this.step,
    this.maxWidth = 500,
    super.key,
  });

  final String title;
  final String description;
  final bool loading;
  final List<Widget> fields;
  final List<Widget> actions;

  /// (current, total) for multi-step flows.
  final (int, int)? step;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final step = this.step;
    return TRSurface.page(
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: TRSpacing.large,
              vertical: TRSpacing.twoExtraLarge,
            ),
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: TRSpacing.small,
                      runSpacing: TRSpacing.small,
                      children: [
                        Brand(),
                        SizedBox(
                          width: TRMeasurements.compactPickerWidth,
                          child: LanguagePicker(compact: true),
                        ),
                      ],
                    ),
                    const SizedBox(height: TRSpacing.twoExtraLarge),
                    if (step != null) ...[
                      Row(
                        spacing: TRSpacing.medium,
                        children: [
                          ExcludeSemantics(
                            child: TRText(
                              context.l10n.setupStep(step.$1 + 1, step.$2),
                              variant: TRTextVariant.bodySm,
                              color: TRTextColor.muted,
                            ),
                          ),
                          Expanded(
                            child: StepDots(current: step.$1, total: step.$2),
                          ),
                        ],
                      ),
                      const SizedBox(height: TRSpacing.large),
                    ],
                    if (loading) const LoadingLine(.42) else TRText(title, variant: TRTextVariant.headingLg),
                    const SizedBox(height: TRSpacing.small),
                    if (loading) const LoadingLine(.78) else TRText(description, color: TRTextColor.muted),
                    const SizedBox(height: TRSpacing.extraLarge),
                    ...[
                      for (final (i, f) in fields.indexed) ...[
                        if (i > 0) const SizedBox(height: TRSpacing.large),
                        f,
                      ],
                    ],
                    const SizedBox(height: TRSpacing.extraLarge),
                    TextFieldTapRegion(
                      child: constraints.maxWidth < TRBreakpoints.compact
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: TRSpacing.small,
                              children: actions.reversed.toList(),
                            )
                          : Wrap(
                              alignment: WrapAlignment.end,
                              runSpacing: TRSpacing.small,
                              spacing: TRSpacing.small,
                              children: actions,
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class Brand extends StatelessWidget {
  const Brand({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: TRSpacing.small,
      children: [
        Container(
          width: TRSpacing.twoExtraLarge,
          height: TRSpacing.twoExtraLarge,
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: const BorderRadius.all(TRRadii.large),
          ),
          child: Icon(LucideIcons.sparkles, size: TRControlMetrics.inlineIcon, color: colors.onPrimary),
        ),
        const TRText('Unum', variant: TRTextVariant.headingMd),
      ],
    );
  }
}

/// Segmented progress for wizards: one bar per step.
class StepDots extends StatelessWidget {
  const StepDots({required this.current, required this.total, super.key});

  /// Zero-based.
  final int current;
  final int total;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Semantics(
      label: context.l10n.setupStep(current + 1, total),
      excludeSemantics: true,
      child: Row(
        spacing: TRSpacing.extraSmall,
        children: [
          for (var i = 0; i < total; i++)
            Expanded(
              child: AnimatedContainer(
                duration: TRMotion.normal,
                height: TRSpacing.extraSmall,
                decoration: BoxDecoration(
                  color: i <= current ? colors.primary : colors.surfaceMuted,
                  borderRadius: const BorderRadius.all(TRRadii.full),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class ErrorAlert extends StatelessWidget {
  const ErrorAlert(this.message, {this.title, super.key});

  final String message;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return TRAlert(
      variant: TRStatusVariant.danger,
      icon: const Icon(LucideIcons.circleAlert),
      title: Text(title ?? context.l10n.commonSomethingWentWrong),
      description: Text(message),
    );
  }
}

/// Shared query field for the command palette and page searches.
class SearchInput extends StatelessWidget {
  const SearchInput({
    required this.controller,
    required this.placeholder,
    required this.onChanged,
    this.focusNode,
    this.onSubmitted,
    this.onClear,
    this.showIcon = false,
    this.loading = false,
    super.key,
  });
  final TextEditingController controller;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final bool showIcon;
  final bool loading;
  final FocusNode? focusNode;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller,
    builder: (context, value, _) => TRTextField(
      controller: controller,
      placeholder: placeholder,
      autofocus: true,
      focusNode: focusNode,
      onSubmitted: onSubmitted,
      leadingIcon: showIcon ? LucideIcons.search : null,
      onChanged: onChanged,
      suffix: loading ? const TRSpinner(uiSize: TRUiSize.sm) : null,
      trailingAction: loading || value.text.isEmpty
          ? null
          : TRFieldAction(
              icon: LucideIcons.x,
              label: context.l10n.filesClear,
              onPressed:
                  onClear ??
                  () {
                    controller.clear();
                    onChanged('');
                  },
            ),
      textInputAction: TextInputAction.search,
    ),
  );
}

/// Full-page searches share one fixed header. The desktop command dialog
/// uses the same input but retains its own keyboard navigation and tabs.
class SearchHeader extends StatelessWidget {
  const SearchHeader({
    required this.controller,
    required this.field,
    required this.onBack,
    this.filter,
    super.key,
  });
  final TextEditingController controller;
  final Widget field;
  final VoidCallback onBack;
  final Widget? filter;
  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    onKeyEvent: (_, event) {
      if (event is! KeyDownEvent ||
          event.logicalKey != LogicalKeyboardKey.escape ||
          (controller.value.isComposingRangeValid && !controller.value.composing.isCollapsed)) {
        return KeyEventResult.ignored;
      }
      onBack();
      return KeyEventResult.handled;
    },
    child: TRPaneHeader.standard(
      divider: false,
      contentMaxWidth: pageMaxWidth,
      leading: TRPaneLeading.icon(
        label: context.l10n.commonBack,
        icon: LucideIcons.arrowLeft,
        onPressed: onBack,
      ),
      title: TRPaneTitle.custom(field),
      trailing: filter == null ? null : TRPaneTrailing.icons(filter!),
    ),
  );
}

/// Let the pane own the same header geometry in both modes. In search mode
/// the inset belongs to the viewport rather than its scrollable content.
Widget pagePane({required Widget header, required Widget body, required bool keepTitle}) => TRFloatingPane(
  keepTitle: keepTitle,
  header: header,
  body: header is SearchHeader
      ? Builder(
          builder: (context) => Column(
            children: [
              SizedBox(height: TRFloatingPane.topInsetOf(context)),
              Expanded(child: body),
            ],
          ),
        )
      : body,
);

class PageBody extends StatelessWidget {
  const PageBody({required this.header, required this.children, this.keepTitle = false, super.key});
  final bool keepTitle;

  final Widget header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final compact =
        (TRAdaptiveLayoutScope.maybeOf(context)?.widthClass ??
            TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width)) ==
        TRAdaptiveWidthClass.compact;
    final pane = pagePane(
      keepTitle: keepTitle,
      header: header,
      body: TRUiDensityScope(
        density: TRUiDensityScope.of(context),
        controlSize: TRUiDensityScope.controlSizeOf(context),
        child: Builder(
          builder: (context) {
            Widget content(Widget child) => Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: pageMaxWidth),
                child: child,
              ),
            );
            final insets = EdgeInsets.only(
              top: header is SearchHeader
                  ? TRSpacing.extraLarge
                  : TRFloatingPane.topInsetOf(context) + TRSpacing.extraLarge,
              left: TRSpacing.large,
              right: TRSpacing.large,
            );
            return ListView(
              padding: insets.copyWith(bottom: TRSpacing.extraLarge),
              children: [
                content(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: TRSpacing.large,
                    children: children,
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    // Match the split navigation header on the first frame, including skeletons.
    return compact ? pane : TRUiDensityScope(controlSize: TRUiSize.lg, child: pane);
  }
}

/// A settings heading and its content share one column. Only the grouped
/// controls own a surface. Use Section.list for complex divided disclosures.
class Section extends StatelessWidget {
  const Section({required this.title, this.description, this.child, this.trailing, this.footer, super.key})
    : rows = null;
  const Section.list({required this.title, this.description, required List<Widget> children, super.key})
    : rows = children,
      child = null,
      trailing = null,
      footer = null;
  final List<Widget>? rows;
  final String title;
  final String? description;
  final Widget? child, trailing;
  final List<Widget>? footer;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.medium,
    children: [
      TRSectionHeader(title: title, description: description, trailing: trailing),
      if (rows case final items?) TRSettingsForm(children: items),
      ?child,
      if (footer case final actions?)
        Wrap(
          alignment: WrapAlignment.end,
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          children: actions,
        ),
    ],
  );
}
