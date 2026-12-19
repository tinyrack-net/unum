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
      child: child,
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
const double pageMaxWidth = 1024;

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
    return Scaffold(
      body: SafeArea(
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
                        SizedBox(width: 168, child: LanguagePicker(compact: true)),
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
                      child: constraints.maxWidth < 600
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
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: const BorderRadius.all(TRRadii.large),
          ),
          child: Icon(LucideIcons.sparkles, size: 18, color: colors.onPrimary),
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
                height: 4,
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

/// Standard page body: header, then a scrollable column of sections with a
/// readable max width.
class PageBody extends StatelessWidget {
  const PageBody({required this.header, required this.children, super.key});

  final Widget header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Match the navigation pane's large controls when the panes sit side by side.
        if (TRAdaptiveLayoutScope.maybeOf(context)?.widthClass == TRAdaptiveWidthClass.compact)
          header
        else
          TRUiDensityScope(controlSize: TRUiSize.lg, child: header),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: TRSpacing.large, vertical: TRSpacing.extraLarge),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: pageMaxWidth),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: TRSpacing.large,
                    children: children,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Titled settings card. Use Section.list when the body consists of divided rows.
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
  final Widget? child;
  final Widget? trailing;
  final List<Widget>? footer;

  @override
  Widget build(BuildContext context) {
    final footer = this.footer;
    final header = Row(
      spacing: TRSpacing.medium,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: TRSpacing.extraSmall,
            children: [
              TRText(title, variant: TRTextVariant.headingSm),
              if (description != null)
                TRText(description!, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
            ],
          ),
        ),
        if (trailing != null) Semantics(container: true, child: trailing),
      ],
    );
    if (rows case final items?) return TRListCard(header: header, children: items);
    return TRCard(
      padding: TRCardPadding.lg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          if (child != null) ...[const SizedBox(height: TRSpacing.large), child!],
          if (footer != null) ...[
            const SizedBox(height: TRSpacing.large),
            Row(mainAxisAlignment: MainAxisAlignment.end, spacing: TRSpacing.small, children: footer),
          ],
        ],
      ),
    );
  }
}

/// One region above the navigator, shared by routes, dialogs and background checks.
class AppToasts extends InheritedWidget {
  const AppToasts({required this.controller, required super.child, super.key});
  final TRToastController controller;

  @override
  bool updateShouldNotify(AppToasts oldWidget) => oldWidget.controller != controller;
}

void snack(BuildContext context, String message, {String? id, bool error = false, Widget? action}) {
  context.getInheritedWidgetOfExactType<AppToasts>()?.controller.show(
    TRToastData(
      id: id ?? message,
      title: Text(message),
      action: action,
      variant: error ? TRStatusVariant.danger : TRStatusVariant.neutral,
      duration: Duration(seconds: error ? 5 : 3),
    ),
  );
}
