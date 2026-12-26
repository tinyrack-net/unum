import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../demo/demo_session.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'settings_page.dart' show SettingsCategory;

// Match the browser workspace's Unicode alphanumeric and scalar-count rules.
final _profileName = RegExp(r'^[\p{Alphabetic}\p{N}_-]{1,32}$', unicode: true);

class BrowserSettings extends StatefulWidget {
  const BrowserSettings({required this.session, this.leading, this.profile, this.creating = false, super.key})
    : assert(!creating || profile == null);
  final String? profile;
  final bool creating;
  final AppSession session;
  final Widget? leading;

  @override
  State<BrowserSettings> createState() => _BrowserSettingsState();
}

class _BrowserSettingsState extends State<BrowserSettings>
    with CommandLane, SettingsAsyncAction, SettingsEditorController {
  @override
  bool get dirty => _name.text.trim().isNotEmpty;
  @override
  bool get saving => busy && _profiles != null;

  @override
  void initState() {
    super.initState();
    if (widget.creating) protect(widget.session, SettingsDraft.browserProfile);
  }

  @override
  AppSession get actionSession => widget.session;

  final _name = TextEditingController();
  List<BrowserProfile>? _profiles;
  bool _visible = false;

  // The list stays mounted below both editors. Refresh its counts on return.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.isCurrentOf(context) ?? true;
    if (current == _visible) return;
    _visible = current;
    if (current && (_profiles == null || (!widget.creating && widget.profile == null))) {
      runRead(_load);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    _profiles = await widget.session.api.browserProfiles();
  }

  String? _nameError(AppLocalizations l, String name) {
    if (name.isEmpty) return null;
    if (!_profileName.hasMatch(name)) return l.browserNameHelp;
    return _profiles!.any((p) => p.name == name) ? l.browserNameTaken : null;
  }

  bool get _atLimit => (_profiles?.length ?? 0) >= 32;

  bool get _canCreate => !busy && _profiles != null && !_atLimit;

  Future<void> _create() async {
    final name = _name.text.trim();
    if (!_canCreate || name.isEmpty || _nameError(context.l10n, name) != null) return;
    await run(() async {
      await widget.session.api.addBrowserProfile(name);
      releaseDraft();
      _go(Routes.browserProfile(name));
    });
  }

  void _go(String path) {
    if (mounted && ModalRoute.isCurrentOf(context) == true) context.go(path);
  }

  Widget _creation(BuildContext context) => ValueListenableBuilder(
    valueListenable: _name,
    builder: (context, value, _) {
      final l = context.l10n;
      final name = value.text.trim();
      final issue = _profiles == null ? null : _nameError(l, name);
      final valid = _canCreate && name.isNotEmpty && issue == null;
      return SettingsPage(
        pattern: Editing(
          label: l.browserAddProfile,
          save: valid ? _create : null,
          busy: busy && _profiles != null,
        ),
        heading: SettingsHeading.secondary(l.browserNewProfile, readingColumn: true),
        leading: widget.leading,
        error: error,
        retry: retryRead,
        children: [
          if (_atLimit)
            AppText.support(l.browserProfileLimit)
          else
            TRTextField(
              controller: _name,
              enabled: !busy || _profiles == null,
              autofocus: true,
              label: l.commonName,
              errorText: issue,
              helperText: issue == null ? l.browserNameHelp : null,
              onSubmitted: valid ? (_) => _create() : null,
            ),
        ],
      );
    },
  );

  Future<void> _rename(String profile) async {
    final l = context.l10n;
    final next = await showTREditor<String>(
      context: context,
      builder: (_) => _ProfileEditor(profile, _nameError),
    );
    if (next == null || !mounted) return;
    await run(() async {
      try {
        await widget.session.api.renameBrowserProfile(profile, next);
        _go(Routes.browserProfile(next));
      } on ApiException catch (e) {
        if (e.status == 409) {
          throw ApiException(
            409,
            e.message == 'browser profile in use' ? l.browserInUse : l.browserNameTaken,
          );
        }
        if (e.status == 400) throw ApiException(400, l.browserNameHelp);
        rethrow;
      }
    });
  }

  Widget _loginRow(BuildContext context, String profile, ProfileLogin login) {
    final named = login.name != login.origin;
    final label = context.l10n.browserUnlink;
    final disconnect = busy ? null : () => _unlink(profile, login);
    return TRNavigationRow.staticContent(
      label: Text(login.name),
      description: named ? Text(login.origin) : null,
      trailing: TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)
          ? TRSettingsAction.icon(
              label: label,
              icon: const Icon(LucideIcons.unlink),
              intent: AppAction.destructive,
              onPressed: disconnect,
            )
          : TRSettingsAction(label: label, intent: AppAction.destructive, onPressed: disconnect),
    );
  }

  Future<void> _unlink(String profile, ProfileLogin login) async {
    final l = context.l10n;
    final details = l.browserUnlinkDetails(login.name, profile);
    final target = login.name == login.origin ? details : '$details\n${login.origin}';
    if (await confirmSettingsDanger(
          context,
          title: l.browserUnlinkTitle,
          description: '$target\n\n${l.browserUnlinkWarning}',
          action: l.browserUnlink,
        ) &&
        mounted) {
      await runThenRead(() => widget.session.api.unlinkBrowserLogin(profile, login.id), _load);
    }
  }

  Future<void> _remove(String profile) async {
    final l = context.l10n;
    if (await confirmSettingsDanger(
          context,
          title: l.commonDeletePrompt(profile),
          action: l.commonDelete,
          description: l.browserDeleteWarning,
        ) &&
        mounted) {
      await run(() async {
        await widget.session.api.deleteBrowserProfile(profile);
        _go(Routes.settingsCategory(SettingsCategory.browser));
      });
    }
  }

  Future<void> _reset(String profile, {required bool unlink}) async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: unlink ? l.browserResetTitle(profile) : l.browserClearTitle(profile),
      action: unlink ? l.browserResetAction : l.browserClearAction,
      description: unlink ? l.browserResetWarning : l.browserClearWarning,
    );
    if (!approved || !mounted) return;
    await runThenRead(() async {
      await widget.session.api.resetBrowserProfile(profile, unlink: unlink);
      if (mounted) {
        TRToast.show(
          context,
          message: unlink ? l.browserResetDone : l.browserClearDone,
          variant: TRStatusVariant.success,
        );
      }
    }, _load);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.creating) return _creation(context);
    if (widget.profile case final name?) return _detail(context, name);
    final l = context.l10n;
    final create = CollectionCreate(
      l.browserNewProfile,
      _canCreate ? () => context.go(Routes.browserNew) : null,
    );
    return SettingsPage(
      pattern: Collection(create: create),
      heading: const SettingsHeading.category(SettingsCategory.browser),
      leading: widget.leading,
      error: error,
      retry: retryRead,
      children: [
        ...settingsCollection<BrowserProfile>(
          items: _profiles,
          error: error,
          skeleton: const LoadingRows(settings: true, description: true),
          empty: create.empty(),
          content: (profiles) => [
            TRSettingsGroup(
              children: [
                for (final p in profiles)
                  TRNavigationRow(
                    label: Text(p.name),
                    description: Text(
                      [
                        if (p.name == 'default') l.commonDefault,
                        l.browserLoginCount(p.logins.length),
                      ].join(' · '),
                    ),
                    onPressed: () => context.go(Routes.browserProfile(p.name)),
                  ),
              ],
            ),
          ],
        ),
        if (_atLimit) AppText.support(l.browserProfileLimit),
      ],
    );
  }

  Widget _detail(BuildContext context, String name) {
    final l = context.l10n;
    final profile = _profiles?.where((p) => p.name == name).firstOrNull;
    final missing = _profiles != null && profile == null;
    final disabled = busy || profile == null;
    if (name == 'default' && !disabled) {
      widget.session.onScenario(context, 'browser.reset', () => _reset(name, unlink: true));
    }
    TRNavigationRow danger(String label, String description, VoidCallback action) => TRNavigationRow(
      label: AppText.destructive(label),
      description: Text(description),
      disclosure: false,
      onPressed: disabled ? null : action,
    );
    return SettingsPage(
      pattern: const Detail(),
      heading: SettingsHeading.secondary(name, readingColumn: true),
      leading: widget.leading,
      error: error ?? (missing ? l.browserProfileMissing : null),
      retry: retryRead,
      children: [
        if (profile != null || busy) ...[
          if (name != 'default')
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(l.browserRename),
                  disclosure: false,
                  onPressed: disabled ? null : () => _rename(name),
                ),
              ],
            ),
          Section.list(
            title: l.browserLogins,
            children: [
              if (profile == null)
                const TRNavigationRow.staticContent(label: LoadingRegion(child: LoadingLine(.5)))
              else if (profile.logins.isEmpty)
                TRNavigationRow.staticContent(label: AppText.secondary(l.browserNoLogins))
              else
                for (final login in profile.logins) _loginRow(context, name, login),
            ],
          ),
          TRSettingsGroup(
            children: [
              danger(l.browserClearAction, l.browserClearDescription, () => _reset(name, unlink: false)),
              danger(l.browserResetAction, l.browserResetDescription, () => _reset(name, unlink: true)),
              if (name != 'default')
                danger(l.browserDeleteAction, l.browserDeleteDescription, () => _remove(name)),
            ],
          ),
        ],
      ],
    );
  }
}

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor(this.profile, this.nameError);
  final String profile;
  final String? Function(AppLocalizations, String) nameError;

  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor> {
  late final name = TextEditingController(text: widget.profile);

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: name,
    builder: (context, value, _) {
      final l = context.l10n;
      final text = value.text.trim();
      final issue = text == widget.profile ? null : widget.nameError(l, text);
      return AppEditor(
        title: Text(l.browserRename),
        fields: {name: widget.profile},
        content: TRTextField(
          controller: name,
          label: l.commonName,
          autofocus: true,
          errorText: issue,
          helperText: issue == null ? l.browserNameHelp : null,
        ),
        primaryAction: TRButton(
          intent: AppAction.commit,
          onPressed: text.isEmpty || text == widget.profile || issue != null
              ? null
              : () => Navigator.pop(context, text),
          child: Text(l.homeRename),
        ),
      );
    },
  );
}
