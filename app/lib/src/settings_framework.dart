import 'command_lane.dart';
import 'action_roles.dart';

import 'package:go_router/go_router.dart';

import 'pages/settings_page.dart' show SettingsCategory;
import 'router.dart';

import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'core_client.dart';
import 'editor.dart' show confirmDiscard, confirmDanger;
import 'control_sizes.dart';
import 'l10n/localization.dart';
import 'session.dart';
import 'loading.dart';
import 'text_roles.dart';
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

/// One command owns availability and dispatch for both entry points.
final class CollectionCreate {
  const CollectionCreate(this.label, this.invoke);
  final String label;
  final VoidCallback? invoke;

  SettingsEmptyState empty({String? title, String? description, Widget? leading}) =>
      SettingsEmptyState._action(
        title ?? label,
        description: description,
        leading: leading,
        onPressed: invoke,
      );
}

final class Collection extends SettingsPattern {
  const Collection({this.create, this.secondary = const []});
  final CollectionCreate? create;
  final List<TRPaneAction> secondary;
  @override
  List<TRPaneAction> get actions => [
    ...secondary,
    if (create case final add?)
      TRPaneAction(label: add.label, iconOnly: true, icon: LucideIcons.plus, onPressed: add.invoke),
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
  const Editing({
    required this.label,
    required VoidCallback? save,
    VoidCallback? onInvalidSubmit,
    required this.dirty,
    required this.valid,
    required this.busy,
    this.showSaveProgress = true,
    this.saveIcon = LucideIcons.save,
  }) : save = dirty && valid && !busy ? save : null,
       _invalidSubmit = dirty && !valid && !busy ? onInvalidSubmit : null;

  // Opt-in: an invalid draft can reveal errors, never run the mutation.
  final VoidCallback? _invalidSubmit;
  final String label;
  final bool dirty;
  final bool valid;
  final VoidCallback? save;
  final bool busy;
  final bool showSaveProgress;
  final IconData saveIcon;

  /// Shared by the ordinary header, the searchable header and Ctrl/Cmd+S.
  VoidCallback? get onSave => save ?? _invalidSubmit;
  bool get loading => busy && showSaveProgress;

  @override
  List<TRPaneAction> get actions => [
    TRPaneAction(
      label: label,
      icon: saveIcon,
      iconOnly: true,
      intent: AppAction.commit,
      onPressed: onSave,
      loading: loading,
    ),
  ];
}

/// Categories can carry scope guidance. Editors and viewers use task titles.
class SettingsHeading {
  const SettingsHeading.category(SettingsCategory category)
    : readingColumn = true,
      _text = null,
      _category = category,
      _title = null;
  const SettingsHeading.secondary(String title, {this.readingColumn = false})
    : _text = title,
      _category = null,
      _title = null;
  final bool readingColumn;
  const SettingsHeading._custom(TRPaneTitle title)
    : readingColumn = false,
      _text = null,
      _title = title,
      _category = null;

  final SettingsCategory? _category;
  final String? _text;
  final TRPaneTitle? _title;
}

/// Pages own the query and filter state. Search pins the field above results.
/// An [Editing] page keeps its Save command as the last action in both modes.
class BrowseTools {
  const BrowseTools({
    required this.controller,
    required this.placeholder,
    required this.changed,
    required this.searching,
    required this.toggle,
    this.filter,
    this.view,
  }) : _standalone = false;
  const BrowseTools.standalone({
    required this.controller,
    required this.placeholder,
    required this.changed,
    required this.toggle,
  }) : _standalone = true,
       searching = true,
       filter = null,
       view = null;
  final bool _standalone;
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

    Widget field() => SearchInput(controller: controller, placeholder: placeholder, onChanged: changed);
    if (_standalone) {
      return SearchHeader.standalone(context, controller: controller, onBack: close, field: field());
    }
    final create = pattern is Collection ? pattern.create : null;
    final edit = pattern is Editing ? pattern : null;
    assert((create == null && edit == null) || view == null);
    final start = leading == null ? null : TRPaneLeading.custom(leading);
    final end = TRPaneTrailing.icons(
      TRIconButton(
        appearance: AppAction.auxiliary,
        label: searching ? context.l10n.commonCancel : context.l10n.commonSearch,
        icon: const Icon(LucideIcons.search),
        onPressed: searching ? close : toggle,
      ),
      filter,
      create != null
          ? TRIconButton(
              label: create.label,
              icon: const Icon(LucideIcons.plus),
              appearance: AppAction.auxiliary,
              onPressed: create.invoke,
            )
          : edit == null
          ? view
          : TRIconButton(
              label: edit.label,
              icon: Icon(edit.saveIcon),
              intent: AppAction.commit,
              appearance: AppAction.submit,
              loading: edit.loading,
              onPressed: edit.onSave,
            ),
    );
    if (searching) {
      return SearchHeader(
        controller: controller,
        onBack: close,
        leading: start,
        trailing: end,
        field: field(),
      );
    }
    return TRPaneHeader.standard(title: TRPaneTitle.text(title), leading: start, trailing: end);
  }

  static Widget choices({
    required String label,
    required Map<String, String> items,
    required String value,
    required ValueChanged<String?> change,
    Map<String, int>? counts,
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
          trailingIcon: switch (counts?[item.key]) {
            final count? => AppText.support('$count'),
            null => null,
          },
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
    this.tools,
    this.collection,
    this.next,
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
       collection = null,
       next = null,
       children = const [],
       error = null,
       retry = null;
  final Widget? viewport;
  final Widget? collection;
  final VoidCallback? next;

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
       collection = null,
       next = null,
       document = true,
       heading = SettingsHeading._custom(title),
       viewport = null;
  final BrowseTools? tools;
  final bool document;
  final SettingsPattern pattern;
  final SettingsHeading heading;
  final Widget? leading;
  final String? error;
  // Only pass a read operation. Failed mutations must not be replayed.
  final VoidCallback? retry;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final category = heading._category;
    final title = category?.label(context.l10n) ?? heading._text;
    // Category pages use the same reading column as chat. Keep tools,
    // editors, file grids and full-pane viewers on their own wider rails.
    final limit = heading.readingColumn ? TRChatTypography.columnWidth : pageMaxWidth;
    final header =
        tools?.header(context, title!, leading, pattern) ??
        TRPaneHeader.standard(
          title: heading._title ?? TRPaneTitle.text(title!),
          leading: leading == null ? null : TRPaneLeading.custom(leading!),
          paneActions: pattern.actions,
        );
    final compact =
        (TRAdaptiveLayoutScope.maybeOf(context)?.widthClass ??
            TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width)) ==
        TRAdaptiveWidthClass.compact;
    if (viewport case final content?) {
      final pane = pagePane(header: header, body: content);
      return compact
          ? pane
          : TRUiDensityScope(
              controlSize: UnumSize.desktopForm,
              popupSize: UnumSize.desktopChrome,
              child: pane,
            );
    }
    final body = document
        ? Column(
            children: [
              if (compact)
                header
              else
                TRUiDensityScope(
                  controlSize: UnumSize.desktopForm,
                  popupSize: UnumSize.desktopChrome,
                  child: header,
                ),
              Expanded(
                child: TRDocumentLayout(
                  page: true,
                  child: TRFlowColumn.related(
                    mainAxisSize: MainAxisSize.max,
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
            collection: collection,
            next: error == null ? next : null,
            contentMaxWidth: limit,
            header: header,
            children: [
              if (error case final message?) SettingsErrorState(message, retry: retry),
              ...children,
            ],
          );
    if (pattern case final Editing edit) {
      return SaveBindings(
        save: edit.onSave,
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
  Widget build(BuildContext context) => TRFlowColumn.group(
    mainAxisSize: MainAxisSize.max,
    children: [
      ErrorAlert(message, title: title),
      if (retry != null) TRButton(onPressed: retry, child: Text(context.l10n.routerRetry)),
    ],
  );
}

/// Entity deletion and other destructive commands belong at the end of a page.
/// The callback owns the confirmation, including any fresh impact lookup.
TRNavigationRow settingsDangerRow({
  required String label,
  required bool busy,
  required bool dirty,
  required VoidCallback? onPressed,
  String? description,
}) => TRNavigationRow(
  label: AppText.destructive(label),
  description: description == null ? null : Text(description),
  disclosure: false,
  onPressed: busy || dirty ? null : onPressed,
);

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
        settingsDangerRow(
          label: action.label,
          busy: busy,
          dirty: false,
          onPressed: () async {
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
    : disclosure = false,
      actionable = false,
      onPressed = null;
  factory SettingsEmptyState.clearFilters(
    String title, {
    required String description,
    required VoidCallback clear,
  }) => SettingsEmptyState._action(title, disclosure: false, description: description, onPressed: clear);

  const SettingsEmptyState._action(
    this.title, {
    required this.onPressed,
    this.description,
    this.leading,
    this.disclosure = true,
  }) : actionable = true;
  final String title;
  final String? description;
  final Widget? leading;
  final bool actionable, disclosure;
  final VoidCallback? onPressed;
  @override
  Widget build(BuildContext context) {
    final help = description == null ? null : Text(description!);
    return TRSettingsGroup(
      children: [
        actionable
            ? TRNavigationRow(
                label: Text(title),
                disclosure: disclosure,
                leading: leading,
                description: help,
                onPressed: onPressed,
              )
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

/// Single-flight for pages with one write lane. Resource-scoped mutations
/// (e.g. independent MCP servers) keep their own per-id concurrency guards.
mixin SettingsAsyncAction<T extends StatefulWidget> on State<T>, CommandLane<T> {
  AppSession get actionSession;
  bool get busy => commandBusy;
  String? error;
  void settled() {}
  // Only a failed read may register a retry. Never retain a mutation closure.
  VoidCallback? _retryRead;
  bool get canRetryRead => true;
  VoidCallback? get retryRead {
    final retry = _retryRead;
    if (error == null || busy || retry == null) return null;
    // An old callback must not start a new operation after a refresh, write,
    // second failure or route replacement. Recheck on invocation, not build.
    return () {
      if (mounted && !busy && error != null && identical(_retryRead, retry) && canRetryRead) retry();
    };
  }

  void readFailed(String message, VoidCallback retry) {
    error = message;
    _retryRead = () => retry();
  }

  VoidCallback _readCallback(Future<void> Function() read) =>
      () => runRead(read);

  Future<void> runRead(Future<void> Function() read) => _execute(read: read);

  /// Hold the same lane through reconciliation, but store only the read as a
  /// retry. A failed or uncertain write never advances to the read stage.
  Future<void> runThenRead(Future<void> Function() write, Future<void> Function() read) =>
      _execute(write: write, read: read);

  Future<void> run(Future<void> Function() task) => _execute(write: task);

  Future<void> _execute({Future<void> Function()? write, Future<void> Function()? read}) async {
    var reading = false;
    await runCommand(
      () async {
        final session = actionSession;
        try {
          if (write != null) await write();
          if (mounted && read != null) {
            reading = true;
            await read();
          }
        } on ApiException catch (e) {
          if (e.unauthorized) {
            await session.unauthorized();
          } else {
            error = e.message;
          }
        } on Exception catch (e) {
          error = e.toString();
        }
      },
      onStart: () {
        _retryRead = null;
        error = null;
      },
      onFinish: () {
        if (error != null && reading && read != null) _retryRead = _readCallback(read);
        settled();
      },
    );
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
}) => confirmDanger(context, title: title, action: action, description: description);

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

/// The archive and file APIs share the same retention choices. The caller
/// keeps its own expiry rules and destructive confirmation.
String retentionPeriod(AppLocalizations l, int days) => switch (days) {
  0 => l.filesForever,
  365 => l.filesYear,
  _ => l.filesDays(days),
};

TRSelect<int> retentionChoice(
  BuildContext context, {
  required String label,
  required int? days,
  required bool loading,
  required bool enabled,
  required ValueChanged<int?> onChanged,
}) {
  final l = context.l10n;
  if (loading) return TRSelect<int>.loading(inlineValue: true, label: label, loadingLabel: l.demoLoading);
  return TRSelect<int>.controlled(
    inlineValue: true,
    label: label,
    presentation: TRSelectPresentation.adaptive(context),
    value: days,
    enabled: enabled,
    items: [
      for (final d in const [0, 7, 30, 90, 180, 365]) TRSelectItem(value: d, label: retentionPeriod(l, d)),
    ],
    onValueChange: onChanged,
  );
}

/// Keep the capability-specific scope visible at the point of choice.
TRSelect<String> accessChoice(
  BuildContext context, {
  required String label,
  required String? access,
  required bool enabled,
  required ({String off, String read, String write}) descriptions,
  required ValueChanged<String> onChanged,
}) {
  final l = context.l10n;
  if (access == null) {
    return TRSelect<String>.loading(inlineValue: true, label: label, loadingLabel: l.demoLoading);
  }
  return TRSelect<String>.controlled(
    inlineValue: true,
    label: label,
    presentation: TRSelectPresentation.adaptive(context),
    enabled: enabled,
    value: access,
    items: [
      TRSelectItem(value: 'off', label: l.mcpOff, description: descriptions.off),
      TRSelectItem(value: 'read', label: l.commonReadOnly, description: descriptions.read),
      TRSelectItem(value: 'read_write', label: l.environmentsReadWrite, description: descriptions.write),
    ],
    onValueChange: (v) {
      if (v != null && v != access) onChanged(v);
    },
  );
}

/// Search links address stable section ids, not translated labels. Attach the
/// key only when the section exists (some sections load asynchronously).
class SettingsTarget extends InheritedWidget {
  SettingsTarget({required this.section, required super.child, super.key});
  final String section;
  final _key = GlobalKey();

  static Key? anchor(BuildContext context, String section) {
    final target = context.dependOnInheritedWidgetOfExactType<SettingsTarget>();
    if (target == null || target.section != section) return null;
    final key = target._key;
    if (key.currentContext == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final anchor = key.currentContext;
        if (anchor != null && ModalRoute.isCurrentOf(anchor) != false) {
          Scrollable.ensureVisible(anchor, alignment: .25);
        }
      });
    }
    return key;
  }

  @override
  bool updateShouldNotify(SettingsTarget oldWidget) => oldWidget.section != section;
}
