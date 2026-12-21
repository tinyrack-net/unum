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

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    required this.pattern,
    required this.title,
    required this.children,
    this.leading,
    this.error,
    this.retry,
    super.key,
  }) : document = false;

  /// A bounded document owns its scrolling and uses the entire settings pane.
  const SettingsPage.document({
    required this.pattern,
    required this.title,
    required this.children,
    this.leading,
    this.error,
    this.retry,
    super.key,
  }) : document = true;
  final bool document;
  final SettingsPattern pattern;
  final Widget title;
  final Widget? leading;
  final String? error;
  // Only pass a read operation. Failed mutations must not be replayed.
  final VoidCallback? retry;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final header = TRPaneHeader(
      title: title,
      leading: leading,
      contentMaxWidth: document ? null : pageMaxWidth,
      paneActions: pattern.actions,
    );
    final compact = TRAdaptiveLayoutScope.maybeOf(context)?.widthClass == TRAdaptiveWidthClass.compact;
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
            keepTitle: pattern is Editing || pattern is Workspace || pattern is Detail,
            header: header,
            children: [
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

/// Live lists filter on change. Remote searches submit explicitly and keep
/// the applied query separate from a newly typed draft until the request wins.
class SettingsSearch extends StatelessWidget {
  const SettingsSearch.live({
    required this.onChanged,
    required this.placeholder,
    this.controller,
    this.autofocus = false,
    super.key,
  }) : applied = null,
       submit = null,
       enabled = true;
  const SettingsSearch.remote({
    required TextEditingController this.controller,
    required String this.applied,
    required VoidCallback this.submit,
    required this.placeholder,
    required this.enabled,
    super.key,
  }) : autofocus = false,
       onChanged = null;
  final TextEditingController? controller;
  final String placeholder;
  final ValueChanged<String>? onChanged;
  final String? applied;
  final VoidCallback? submit;
  final bool autofocus, enabled;
  @override
  Widget build(BuildContext context) {
    final input = controller;
    if (input == null) {
      return TRTextField(
        placeholder: placeholder,
        autofocus: autofocus,
        onChanged: onChanged,
        textInputAction: TextInputAction.search,
      );
    }
    return ValueListenableBuilder(
      valueListenable: input,
      builder: (context, value, _) {
        final remote = submit != null;
        final clear = remote ? applied!.isNotEmpty && value.text.trim() == applied : value.text.isNotEmpty;
        return TRTextField(
          controller: input,
          placeholder: placeholder,
          enabled: enabled,
          autofocus: autofocus,
          leadingIcon: remote ? null : LucideIcons.search,
          onChanged: onChanged,
          trailingAction: clear
              ? TRFieldAction(
                  icon: LucideIcons.x,
                  label: context.l10n.filesClear,
                  onPressed: !enabled
                      ? null
                      : () {
                          input.clear();
                          onChanged?.call('');
                          submit?.call();
                        },
                )
              : remote
              ? TRFieldAction(
                  icon: LucideIcons.search,
                  label: context.l10n.commonSearch,
                  onPressed: enabled ? submit : null,
                )
              : null,
          onEditingComplete: remote ? input.clearComposing : null,
          onSubmitted: remote ? (_) => submit!() : null,
          textInputAction: TextInputAction.search,
        );
      },
    );
  }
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
