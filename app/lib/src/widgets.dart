import 'collection_viewport.dart';

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;

import 'product_layout.dart';
import 'control_sizes.dart';
import 'l10n/localization.dart';
import 'loading.dart';
import 'text_roles.dart';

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
      controlSize: phone ? null : UnumSize.desktopForm,
      popupSize: phone ? UnumSize.touch : UnumSize.desktopChrome,
      child: TRAdaptiveActions(child: child),
    );
  }
}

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
    this.description,
    this.loading = false,
    required this.fields,
    required this.actions,
    this.allowLanguageChange = false,
    this.step,
    this.maxWidth = 500,
    super.key,
  });

  final String title;
  final String? description;
  final bool allowLanguageChange;
  final bool loading;
  final List<Widget> fields;
  final List<Widget> actions;

  /// (current, total) for multi-step flows.
  final (int, int)? step;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final step = this.step;
    final locale = allowLanguageChange
        ? context.dependOnInheritedWidgetOfExactType<LocaleScope>()?.notifier
        : null;
    return TRSurface.page(
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => Align(
            alignment: step != null || constraints.maxWidth < TRBreakpoints.compact
                ? Alignment.topCenter
                : Alignment.center,
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(
                horizontal: TRLayoutGap.pageInset,
                vertical: ProductLayout.authInset,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: step == null ? TRMeasurements.inlinePanelWidth : maxWidth,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Expanded(child: Brand()),
                        if (locale != null)
                          TRMenu.icon(
                            label: context.l10n.settingsLanguage,
                            icon: const Icon(LucideIcons.globe),
                            menuChildren: [
                              for (final item in {
                                'system': context.l10n.authSystemLanguage,
                                ...LanguagePicker.names,
                              }.entries)
                                TRMenuItem(
                                  leadingIcon: (locale.value?.toLanguageTag() ?? 'system') == item.key
                                      ? const Icon(LucideIcons.check)
                                      : null,
                                  onPressed: () => locale.select(item.key),
                                  child: Text(item.value),
                                ),
                            ],
                          ),
                      ],
                    ),
                    const SizedBox(height: ProductLayout.authInset),
                    if (step != null) ...[
                      Row(
                        spacing: TRLayoutGap.group,
                        children: [
                          ExcludeSemantics(
                            child: AppText.support(context.l10n.setupStep(step.$1 + 1, step.$2)),
                          ),
                          Expanded(
                            child: StepDots(current: step.$1, total: step.$2),
                          ),
                        ],
                      ),
                      const SizedBox(height: TRLayoutGap.section),
                    ],
                    if (loading) const LoadingLine(.42) else AppText.pageTitle(title),
                    if (loading || description != null) const SizedBox(height: TRLayoutGap.heading),
                    if (loading)
                      const LoadingLine(.78)
                    else if (description case final text?)
                      AppText.secondary(text),
                    const SizedBox(height: TRLayoutGap.feature),
                    TRFlowColumn.fields(children: fields),
                    if (actions.isNotEmpty) ...[
                      const SizedBox(height: TRLayoutGap.feature),
                      TextFieldTapRegion(
                        child: step == null || constraints.maxWidth < TRBreakpoints.compact
                            ? TRFlowColumn.related(children: actions.reversed.toList())
                            : TRActionGroup(alignment: WrapAlignment.end, children: actions),
                      ),
                    ],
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
      spacing: TRLayoutGap.inline,
      children: [
        Container(
          width: ProductLayout.brandSize,
          height: ProductLayout.brandSize,
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: const BorderRadius.all(TRRadii.large),
          ),
          child: Icon(LucideIcons.sparkles, size: TRControlMetrics.inlineIcon, color: colors.onPrimary),
        ),
        AppText.brand('Unum'),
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
    final reduced = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      label: context.l10n.setupStep(current + 1, total),
      excludeSemantics: true,
      child: Row(
        spacing: ProductLayout.stepIndicator,
        children: [
          for (var i = 0; i < total; i++)
            Expanded(
              child: AnimatedContainer(
                // Reset an in-flight tween even when its target has not changed.
                key: ValueKey(reduced),
                duration: reduced ? Duration.zero : TRMotion.normal,
                height: ProductLayout.stepIndicator,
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

/// A problem the user must fix here before continuing. It stays until the
/// input changes. Use a toast only when nothing on the page needs attention.
class InlineError extends StatelessWidget {
  const InlineError(this.message, {super.key});
  final String message;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: TRAlert(
      variant: TRStatusVariant.danger,
      icon: const Icon(LucideIcons.circleAlert),
      title: Text(message),
    ),
  );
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
      appearance: TRFieldAppearance.ghost,
      controller: controller,
      placeholder: placeholder,
      autofocus: true,
      focusNode: focusNode,
      onSubmitted: onSubmitted,
      leadingIcon: showIcon ? LucideIcons.search : null,
      onChanged: onChanged,
      trailingAction: !loading && value.text.isEmpty
          ? null
          : TRFieldAction(
              icon: LucideIcons.x,
              loading: loading,
              label: loading ? context.l10n.demoLoading : context.l10n.filesClear,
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
    required this.leading,
    required this.trailing,
    super.key,
  });
  factory SearchHeader.standalone(
    BuildContext context, {
    required TextEditingController controller,
    required Widget field,
    required VoidCallback onBack,
  }) => SearchHeader(
    controller: controller,
    field: field,
    onBack: onBack,
    leading: TRPaneLeading.icon(
      label: context.l10n.commonBack,
      icon: LucideIcons.arrowLeft,
      onPressed: onBack,
    ),
    trailing: null,
  );
  final TextEditingController controller;
  final Widget field;
  final VoidCallback onBack;
  final TRPaneLeading? leading;
  final TRPaneTrailing? trailing;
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
    child: TRPaneHeader.standard(leading: leading, title: TRPaneTitle.custom(field), trailing: trailing),
  );
}

/// Let the pane own the same header geometry in both modes. In search mode
/// the inset belongs to the viewport rather than its scrollable content.
Widget pagePane({required Widget header, required Widget body}) => TRFloatingPane(
  keepTitle: true,
  titleSurface: false,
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
  const PageBody({
    required this.header,
    required this.children,
    this.collection,
    this.next,
    this.contentMaxWidth = pageMaxWidth,
    super.key,
  });
  final double contentMaxWidth;
  final Widget? collection;
  final VoidCallback? next;

  final Widget header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final compact =
        (TRAdaptiveLayoutScope.maybeOf(context)?.widthClass ??
            TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width)) ==
        TRAdaptiveWidthClass.compact;
    final pane = pagePane(
      header: header,
      body: TRUiDensityScope(
        density: TRUiDensityScope.of(context),
        controlSize: TRUiDensityScope.controlSizeOf(context),
        popupSize: TRUiDensityScope.popupSizeOf(context),
        child: Builder(
          builder: (context) {
            Widget content(Widget child) => Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: contentMaxWidth),
                child: child,
              ),
            );
            final insets = EdgeInsets.only(
              top: header is SearchHeader
                  ? TRLayoutGap.pageBlock
                  : TRFloatingPane.topInsetOf(context) + TRLayoutGap.pageBlock,
              left: TRLayoutGap.pageInset,
              right: TRLayoutGap.pageInset,
            );
            if (collection case final sliver?) {
              return CollectionViewport(
                key: sliver.key,
                sliver: sliver,
                insets: insets.copyWith(bottom: TRLayoutGap.pageBlock),
                maxWidth: contentMaxWidth,
                next: next,
                footer: children.isEmpty ? null : TRFlowColumn.pageGroups(children: children),
              );
            }
            return ListView(
              padding: insets.copyWith(bottom: TRLayoutGap.pageBlock),
              children: [
                content(TRFlowColumn.pageGroups(mainAxisSize: MainAxisSize.max, children: children)),
              ],
            );
          },
        ),
      ),
    );
    // Match the split navigation header on the first frame, including skeletons.
    return compact
        ? pane
        : TRUiDensityScope(controlSize: UnumSize.desktopForm, popupSize: UnumSize.desktopChrome, child: pane);
  }
}

/// A settings heading and its content share one column. Only the grouped
/// controls own a surface. Use Section.list for complex divided disclosures.
class Section extends StatelessWidget {
  const Section({
    required this.title,
    this.description,
    required Widget this.child,
    this.trailing,
    this.footer,
    super.key,
  }) : rows = null;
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
  Widget build(BuildContext context) {
    final content = child ?? TRSettingsForm(children: rows!);
    return TRSettingsSection(
      title: title,
      description: description,
      trailing: trailing,
      child: footer == null
          ? content
          : TRFlowColumn.group(
              children: [
                content,
                TRActionGroup(alignment: WrapAlignment.end, children: footer!),
              ],
            ),
    );
  }
}
