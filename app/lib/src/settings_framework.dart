import 'package:go_router/go_router.dart';

import 'pages/settings_page.dart' show SettingsCategory;
import 'router.dart';

import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'core_client.dart';
import 'editor.dart' show confirmDiscard;
import 'l10n/localization.dart';
import 'session.dart';
import 'loading.dart';
import 'widgets.dart';

/// App-level policies. The design system owns all measurements and surfaces.
/// Only an editor can register Save. Collection creation is always the last
/// (non-overflowing) action, even when an import is available.
sealed class SettingsPattern {
  const SettingsPattern();
  List<TRPaneAction> get actions => const [];
}

final class Preferences extends SettingsPattern {
  const Preferences();
}

final class Information extends SettingsPattern {
  const Information();
}

final class Collection extends SettingsPattern {
  const Collection({this.create, this.secondary = const []});
  final ({String label, VoidCallback? invoke})? create;
  final List<TRPaneAction> secondary;
  @override
  List<TRPaneAction> get actions => [
    ...secondary,
    if (create case final add?)
      TRPaneAction(
        label: add.label,
        iconOnly: true,
        icon: LucideIcons.plus,
        intent: TRIntent.primary,
        onPressed: add.invoke,
      ),
  ];
}

final class Detail extends SettingsPattern {
  const Detail();
  @override
  List<TRPaneAction> get actions => const [];
}

final class Workspace extends SettingsPattern {
  const Workspace(this.actions);
  @override
  final List<TRPaneAction> actions;
}

final class Editing extends SettingsPattern {
  const Editing({required this.label, required this.save, required this.busy, this.remove});
  final String label;
  final VoidCallback? save;
  final bool busy;
  final TRPaneAction? remove;
  @override
  List<TRPaneAction> get actions => [
    ?remove,
    TRPaneAction(label: label, intent: TRIntent.primary, onPressed: busy ? null : save, loading: busy),
  ];
}

/// Category titles and introductions are an inseparable pair. Search,
/// viewers and editors instead supply a title specific to their own task.
class SettingsHeading {
  const SettingsHeading.category(SettingsCategory category)
    : _text = null,
      _category = category,
      _title = null;
  const SettingsHeading.secondary(String title) : _text = title, _category = null, _title = null;
  const SettingsHeading._custom(TRPaneTitle title) : _text = null, _title = title, _category = null;

  final SettingsCategory? _category;
  final String? _text;
  final TRPaneTitle? _title;
}

/// Browsers share the existing pane and scroll surface; search replaces only
/// its heading. The page owns the query so switching views never drops it.
class BrowseTools {
  const BrowseTools({
    required this.controller,
    required this.placeholder,
    required this.changed,
    required this.searching,
    required this.toggle,
    this.filter,
    this.view,
  });
  final TextEditingController controller;
  final String placeholder;
  final ValueChanged<String> changed;
  final bool searching;
  final VoidCallback toggle;
  final Widget? filter, view;

  Widget header(BuildContext context, String title, Widget? leading, SettingsPattern pattern) {
    void close() {
      if (controller.text.isNotEmpty) {
        controller.clear();
        changed('');
      }
      toggle();
    }

    final actions = <Widget>[
      if (!searching)
        TRIconButton(
          appearance: TRAppearance.ghost,
          label: context.l10n.commonSearch,
          icon: const Icon(LucideIcons.search),
          onPressed: toggle,
        ),
      ?filter,
      ?view,
      if (pattern case Collection(create: final add?) when !searching)
        TRIconButton(
          label: add.label,
          icon: const Icon(LucideIcons.plus),
          appearance: TRAppearance.ghost,
          onPressed: add.invoke,
        ),
    ];
    final start = searching
        ? TRIconButton(
            appearance: TRAppearance.ghost,
            label: context.l10n.commonBack,
            icon: const Icon(LucideIcons.arrowLeft),
            onPressed: close,
          )
        : leading;
    // Keep the same trailing rail and hit targets when the title becomes a field.
    final header = TRPaneHeader.standard(
      title: TRPaneTitle.custom(
        Row(
          spacing: TRSpacing.small,
          children: [
            Expanded(
              child: searching
                  ? SettingsSearch.live(
                      controller: controller,
                      placeholder: placeholder,
                      onChanged: changed,
                      autofocus: true,
                      showIcon: false,
                    )
                  : Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            ...actions,
          ],
        ),
      ),
      contentMaxWidth: pageMaxWidth,
      leading: start == null ? null : TRPaneLeading.custom(start),
    );
    return searching
        ? CallbackShortcuts(
            bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
            child: header,
          )
        : header;
  }

  static Widget choices({
    required String label,
    required Map<String, String> items,
    required String value,
    required ValueChanged<String?> change,
    bool enabled = true,
  }) => TRMenu.icon(
    enabled: enabled,
    label: '$label: ${items[value] ?? value}',
    icon: const Icon(LucideIcons.listFilter),
    menuChildren: [
      TRMenuGroupLabel(child: Text(label)),
      for (final item in items.entries)
        TRMenuRadioItem<String>(
          groupValue: value,
          value: item.key,
          closeOnActivate: true,
          onChanged: change,
          child: Text(item.value),
        ),
    ],
  );
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    required this.pattern,
    required this.heading,
    required this.children,
    this.leading,
    this.searchBar,
    this.tools,
    this.error,
    this.retry,
    super.key,
  }) : document = false,
       viewport = null;

  /// A lazy workspace supplies its own scrolling body, including inline errors.
  SettingsPage.workspace({
    required Workspace this.pattern,
    required String title,
    required Widget this.viewport,
    this.tools,
    this.leading,
    super.key,
  }) : document = false,
       heading = SettingsHeading.secondary(title),
       children = const [],
       searchBar = null,
       error = null,
       retry = null;
  final Widget? viewport;

  /// A bounded document owns its scrolling and uses the entire settings pane.
  SettingsPage.document({
    required this.pattern,
    required TRPaneTitle title,
    required this.children,
    this.leading,
    this.error,
    this.retry,
    super.key,
  }) : tools = null,
       document = true,
       heading = SettingsHeading._custom(title),
       viewport = null,
       searchBar = null;
  final BrowseTools? tools;
  final bool document;
  final SettingsPattern pattern;
  final SettingsHeading heading;
  final Widget? leading, searchBar;
  final String? error;
  // Only pass a read operation. Failed mutations must not be replayed.
  final VoidCallback? retry;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final category = heading._category;
    final title = category?.label(context.l10n) ?? heading._text;
    final header =
        tools?.header(context, title!, leading, pattern) ??
        TRPaneHeader.standard(
          title: heading._title ?? TRPaneTitle.text(title!),
          leading: leading == null ? null : TRPaneLeading.custom(leading!),
          contentMaxWidth: document ? null : pageMaxWidth,
          paneActions: pattern.actions,
        );
    final compact =
        (TRAdaptiveLayoutScope.maybeOf(context)?.widthClass ??
            TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width)) ==
        TRAdaptiveWidthClass.compact;
    if (viewport case final content?) {
      final pane = TRFloatingPane(keepTitle: true, header: header, body: content);
      return compact ? pane : TRUiDensityScope(controlSize: TRUiSize.lg, child: pane);
    }
    final body = document
        ? Column(
            children: [
              if (compact) header else TRUiDensityScope(controlSize: TRUiSize.lg, child: header),
              Expanded(
                child: TRDocumentLayout(
                  page: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: TRSpacing.small,
                    children: [
                      if (error case final message?)
                        Flexible(
                          fit: FlexFit.loose,
                          child: SingleChildScrollView(child: SettingsErrorState(message, retry: retry)),
                        ),
                      ...children,
                    ],
                  ),
                ),
              ),
            ],
          )
        : PageBody(
            pinned: searchBar,
            keepTitle: tools != null || pattern is Editing || pattern is Workspace || pattern is Detail,
            header: header,
            children: [
              if (category != null)
                TRText(
                  category.description(context.l10n),
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                ),
              if (error case final message?) SettingsErrorState(message, retry: retry),
              ...children,
            ],
          );
    if (pattern case final Editing edit) {
      return SaveBindings(
        save: edit.busy ? null : edit.save,
        child: AbsorbPointer(
          absorbing: edit.busy,
          child: ExcludeFocus(excluding: edit.busy, child: body),
        ),
      );
    }
    return body;
  }
}

class SettingsErrorState extends StatelessWidget {
  const SettingsErrorState(this.message, {this.retry, this.title, super.key});
  final String message;
  final String? title;
  final VoidCallback? retry;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.medium,
    children: [
      ErrorAlert(message, title: title),
      if (retry != null) TRButton(onPressed: retry, child: Text(context.l10n.routerRetry)),
    ],
  );
}

/// Use a separate group for destructive actions. Only the confirmed callback
/// can mutate data. Do not replay a failed mutation from the page retry button.
class SettingsDangerZone extends StatelessWidget {
  const SettingsDangerZone({required this.actions, required this.busy, super.key});
  final bool busy;
  final List<({String label, String title, String description, VoidCallback confirmed})> actions;
  @override
  Widget build(BuildContext context) => TRSettingsGroup(
    children: [
      for (final action in actions)
        TRNavigationRow(
          label: TRText(action.label, color: TRTextColor.danger),
          disclosure: false,
          onPressed: busy
              ? null
              : () async {
                  final approved = await confirmSettingsDanger(
                    context,
                    title: action.title,
                    action: action.label,
                    description: action.description,
                  );
                  if (approved && context.mounted) action.confirmed();
                },
        ),
    ],
  );
}

/// The page owns its error banner. Keep cached content visible on refresh,
/// never show an empty prompt or a perpetual skeleton on a failed first read.
Iterable<Widget> settingsCollection<T>({
  required List<T>? items,
  required String? error,
  required Widget skeleton,
  required SettingsEmptyState empty,
  required List<Widget> Function(List<T>) content,
  Widget Function(Widget child)? section,
  bool sectionWhenEmpty = true,
}) sync* {
  if (items == null && error != null) return;
  final children = items == null
      ? [LoadingRegion(child: skeleton)]
      : items.isEmpty
      ? [empty]
      : content(items);
  for (final child in children) {
    yield !sectionWhenEmpty && items?.isEmpty == true ? child : section?.call(child) ?? child;
  }
}

class SettingsEmptyState extends StatelessWidget {
  const SettingsEmptyState(this.title, {this.description, this.leading, super.key})
    : actionable = false,
      onPressed = null;
  const SettingsEmptyState.action(
    this.title, {
    required this.onPressed,
    this.description,
    this.leading,
    super.key,
  }) : actionable = true;
  final String title;
  final String? description;
  final Widget? leading;
  final bool actionable;
  final VoidCallback? onPressed;
  @override
  Widget build(BuildContext context) {
    final help = description == null ? null : Text(description!);
    return TRSettingsGroup(
      children: [
        actionable
            ? TRNavigationRow(label: Text(title), leading: leading, description: help, onPressed: onPressed)
            : TRNavigationRow.staticContent(label: Text(title), leading: leading, description: help),
      ],
    );
  }
}

TRPaneAction viewerSearchAction(BuildContext context, String label, SettingsCategory category) =>
    TRPaneAction(
      iconOnly: true,
      label: label,
      icon: LucideIcons.search,
      onPressed: () => context.go(Routes.viewer(category), extra: true),
    );

Widget viewerLink(BuildContext context, String label, SettingsCategory category, {Widget? description}) =>
    TRSettingsGroup(
      children: [
        TRNavigationRow(
          label: Text(label),
          description: description,
          onPressed: () => context.go(Routes.viewer(category)),
        ),
      ],
    );

class SettingsSearch extends StatelessWidget {
  const SettingsSearch.live({
    required this.controller,
    required this.placeholder,
    required this.onChanged,
    this.autofocus = false,
    this.showIcon = true,
    super.key,
  });
  final TextEditingController controller;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final bool autofocus, showIcon;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller,
    builder: (context, value, _) => TRTextField(
      controller: controller,
      placeholder: placeholder,
      autofocus: autofocus,
      leadingIcon: showIcon ? LucideIcons.search : null,
      onChanged: onChanged,
      trailingAction: value.text.isEmpty
          ? null
          : TRFieldAction(
              icon: LucideIcons.x,
              label: context.l10n.filesClear,
              onPressed: () {
                controller.clear();
                onChanged('');
              },
            ),
      textInputAction: TextInputAction.search,
    ),
  );
}

/// Single-flight for pages with one write lane. Resource-scoped mutations
/// (e.g. independent MCP servers) keep their own per-id concurrency guards.
mixin SettingsAsyncAction<T extends StatefulWidget> on State<T> {
  AppSession get actionSession;
  bool busy = false;
  String? error;
  void settled() {}
  Future<void> run(Future<void> Function() task, {bool silent = false}) async {
    if (!mounted || busy) return;
    final session = actionSession;
    busy = true;
    if (!silent) setState(() => error = null);
    try {
      await task();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await session.unauthorized();
      } else {
        error = e.message;
      }
    } on Exception catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      if (mounted) setState(settled);
    }
  }
}

/// Retain the original guard if save fails. Repeated back events share the
/// same confirmation instead of stacking dialogs.
mixin SettingsEditorController<T extends StatefulWidget> on State<T> {
  bool get dirty;
  bool get saving;
  VoidCallback? _release;
  void protect(AppSession session, SettingsDraft draft) {
    releaseDraft();
    _release = session.settingsExits.register(draft, confirmExit);
  }

  void releaseDraft() {
    _release?.call();
    _release = null;
  }

  @override
  void dispose() {
    releaseDraft();
    super.dispose();
  }

  Future<bool>? _pending;
  Future<bool> confirmExit() {
    if (saving) return Future.value(false);
    if (!dirty) return Future.value(true);
    // Do not restore the field and reopen the keyboard as the discard dialog closes.
    FocusScope.of(context).unfocus();
    return _pending ??= confirmDiscard(context).whenComplete(() => _pending = null);
  }
}

Future<bool> confirmSettingsDanger(
  BuildContext context, {
  required String title,
  required String action,
  String? description,
}) async =>
    await showTRAlertDialog<bool>(
      context: context,
      builder: (c) => TRAlertDialog(
        title: Text(title),
        description: description == null ? null : Text(description),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(c, false),
            child: Text(c.l10n.commonCancel),
          ),
          TRButton(intent: TRIntent.danger, onPressed: () => Navigator.pop(c, true), child: Text(action)),
        ],
      ),
    ) ??
    false;

class SaveBindings extends StatelessWidget {
  const SaveBindings({required this.save, required this.child, super.key});
  final VoidCallback? save;
  final Widget child;
  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      for (final key in const [
        SingleActivator(LogicalKeyboardKey.keyS, control: true, includeRepeats: false),
        SingleActivator(LogicalKeyboardKey.keyS, meta: true, includeRepeats: false),
      ])
        key: () => save?.call(),
    },
    child: child,
  );
}
