import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../chat/browser_viewer.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../demo/demo_session.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'settings_page.dart' show SettingsCategory;

// Match the Vault's limits, counted in Unicode scalars.
const _nameLimit = 32, _descriptionLimit = 1000;
final _control = RegExp(r'\p{Cc}', unicode: true);

class BrowserSettings extends StatefulWidget {
  const BrowserSettings({required this.session, this.leading, this.profile, this.creating = false, super.key})
    : assert(!creating || profile == null);

  /// The profile ID.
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
  bool get dirty {
    if (!widget.creating && _original == null) return false;
    return _name.text.trim() != (_original?.name ?? '') ||
        _description.text.trim() != (_original?.description ?? '');
  }

  @override
  bool get saving => _writing;

  @override
  void initState() {
    super.initState();
    if (_editing) protect(widget.session, SettingsDraft.browserProfile);
  }

  @override
  AppSession get actionSession => widget.session;

  final _name = TextEditingController();
  final _description = TextEditingController();
  List<BrowserProfile>? _profiles;
  String? _profile;

  Future<void> _openTab() async {
    final profile = _profile;
    if (profile == null || busy || widget.session.isDemo) return;
    final api = widget.session.api;
    await showTRViewer<void>(
      context: context,
      builder: (_) => BrowserViewer.direct(api: api, profile: profile),
    );
  }

  /// The saved profile this edit started from.
  BrowserProfile? _original;
  bool _writing = false;

  /// A name taken since the last read. Cleared when the name changes.
  bool _nameTaken = false;
  bool get _editing => widget.creating || widget.profile != null;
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
    _description.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final profiles = await widget.session.api.browserProfiles();
    if (!mounted) return;
    _profiles = profiles;
    if (!profiles.any((p) => p.id == _profile)) _profile = null;
    if (widget.profile case final id?) _restore(profiles.where((p) => p.id == id).firstOrNull);
  }

  void _restore(BrowserProfile? profile) {
    _original = profile;
    if (profile == null) return;
    _name.text = profile.name;
    _description.text = profile.description;
  }

  String? _nameError(AppLocalizations l, String name) {
    if (name.isEmpty) return null;
    if (name.runes.length > _nameLimit || _control.hasMatch(name)) return l.browserNameHelp;
    final taken = _nameTaken || _profiles!.any((p) => p.id != widget.profile && p.name == name);
    return taken ? l.browserNameTaken : null;
  }

  bool get _atLimit => (_profiles?.length ?? 0) >= 32;

  bool get _canCreate => !busy && _profiles != null && !_atLimit;

  bool get _valid {
    final name = _name.text.trim();
    return !busy &&
        _profiles != null &&
        (widget.creating ? !_atLimit : _original != null && dirty) &&
        name.isNotEmpty &&
        _nameError(context.l10n, name) == null &&
        _description.text.trim().runes.length <= _descriptionLimit;
  }

  Future<void> _save() async {
    if (!_valid) return;
    final l = context.l10n;
    final api = widget.session.api;
    final original = _original;
    final name = _name.text.trim(), description = _description.text.trim();
    _writing = true;
    BrowserProfile? saved;
    await run(() async {
      try {
        if (original == null) {
          saved = await api.addBrowserProfile(name, description: description);
        } else {
          await api.updateBrowserProfile(original, name: name, description: description);
          saved = BrowserProfile(original.id, name, original.logins, description);
        }
      } on ApiException catch (e) {
        switch ((e.status, e.message)) {
          case (409, 'browser profile changed'):
            throw ApiException(409, l.draftConflict);
          case (409, _):
            _nameTaken = true;
          case (404, _) when original != null:
            throw ApiException(404, l.browserProfileMissing);
          default:
            rethrow;
        }
      }
    });
    if (!mounted) return;
    final result = saved;
    setState(() {
      _writing = false;
      if (result != null && original != null) {
        _profiles = [for (final p in _profiles!) p.id == result.id ? result : p];
        _restore(result);
      }
    });
    if (result == null) return;
    if (original != null) {
      TRToast.show(context, message: l.instructionsSaved, variant: TRStatusVariant.success);
    } else {
      releaseDraft();
      _go(Routes.browserProfile(result.id));
    }
  }

  void _go(String path) {
    if (mounted && ModalRoute.isCurrentOf(context) == true) context.go(path);
  }

  /// Both editors use the same fields, and keep them in place while loading.
  Widget _form(AppLocalizations l) {
    final loading = _profiles == null;
    final enabled = loading ? widget.creating : !busy;
    final issue = loading ? null : _nameError(l, _name.text.trim());
    final length = _description.text.trim().runes.length;
    final count = '$length / $_descriptionLimit';
    return TRSettingsForm(
      children: [
        TRTextField(
          label: l.commonName,
          controller: _name,
          enabled: enabled,
          autofocus: widget.creating,
          textInputAction: TextInputAction.next,
          errorText: issue,
          helperText: issue == null ? l.browserNameHelp : null,
          onChanged: (_) => setState(() => _nameTaken = false),
        ),
        TRTextField(
          label: l.browserDescription,
          controller: _description,
          enabled: enabled,
          placeholder: l.browserDescriptionHint,
          minLines: 3,
          maxLines: null,
          errorText: length > _descriptionLimit ? count : null,
          helperText: length > _descriptionLimit ? null : count,
          onChanged: (_) => setState(() {}),
        ),
      ],
    );
  }

  Widget _creation(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      pattern: Editing(
        label: l.browserAddProfile,
        saveIcon: LucideIcons.plus,
        save: _valid ? _save : null,
        busy: saving,
      ),
      heading: SettingsHeading.secondary(l.browserNewProfile, readingColumn: true),
      leading: widget.leading,
      error: error,
      retry: retryRead,
      children: [if (_atLimit) AppText.support(l.browserProfileLimit) else _form(l)],
    );
  }

  Widget _loginRow(BuildContext context, BrowserProfile profile, ProfileLogin login) {
    final named = login.name != login.origin;
    final label = context.l10n.browserUnlink;
    final disconnect = busy || dirty ? null : () => _unlink(profile, login);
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

  Future<void> _unlink(BrowserProfile profile, ProfileLogin login) async {
    final l = context.l10n;
    final details = l.browserUnlinkDetails(login.name, profile.name);
    final target = login.name == login.origin ? details : '$details\n${login.origin}';
    if (await confirmSettingsDanger(
          context,
          title: l.browserUnlinkTitle,
          description: '$target\n\n${l.browserUnlinkWarning}',
          action: l.browserUnlink,
        ) &&
        mounted) {
      await runThenRead(() => widget.session.api.unlinkBrowserLogin(profile.id, login.id), _load);
    }
  }

  Future<void> _remove(BrowserProfile profile) async {
    final l = context.l10n;
    if (await confirmSettingsDanger(
          context,
          title: l.commonDeletePrompt(profile.name),
          action: l.commonDelete,
          description: l.browserDeleteWarning,
        ) &&
        mounted) {
      await run(() async {
        await widget.session.api.deleteBrowserProfile(profile.id);
        releaseDraft();
        _go(Routes.settingsCategory(SettingsCategory.browser));
      });
    }
  }

  Future<void> _reset(BrowserProfile profile, {required bool unlink}) async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: unlink ? l.browserResetTitle(profile.name) : l.browserClearTitle(profile.name),
      action: unlink ? l.browserResetAction : l.browserClearAction,
      description: unlink ? l.browserResetWarning : l.browserClearWarning,
    );
    if (!approved || !mounted) return;
    await runThenRead(() async {
      await widget.session.api.resetBrowserProfile(profile.id, unlink: unlink);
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
    if (widget.profile case final id?) return _detail(context, id);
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
            Section(
              title: l.directBrowser,
              description: l.directBrowserHint,
              child: TRSettingsForm(
                children: [
                  TRSelect<String>.controlled(
                    presentation: TRSelectPresentation.adaptive(context),
                    label: l.browserProfileLabel,
                    placeholder: l.browserChooseProfile,
                    enabled: !busy,
                    value: _profile,
                    items: [for (final p in profiles) TRSelectItem(value: p.id, label: p.name)],
                    onValueChange: (value) {
                      if (value != null) setState(() => _profile = value);
                    },
                  ),
                  TRActionGroup(
                    alignment: WrapAlignment.end,
                    children: [
                      TRButton(
                        intent: AppAction.commit,
                        onPressed: !busy && !widget.session.isDemo && _profile != null ? _openTab : null,
                        child: Text(l.directBrowserOpen),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            TRSettingsGroup(
              children: [
                for (final p in profiles)
                  TRNavigationRow(
                    label: Text(p.name),
                    description: Text(
                      [
                        if (p.description.isNotEmpty) p.description,
                        l.browserLoginCount(p.logins.length),
                      ].join(' · '),
                    ),
                    onPressed: () => context.go(Routes.browserProfile(p.id)),
                  ),
              ],
            ),
          ],
        ),
        if (_atLimit) AppText.support(l.browserProfileLimit),
      ],
    );
  }

  Widget _detail(BuildContext context, String id) {
    final l = context.l10n;
    final profile = _profiles?.where((p) => p.id == id).firstOrNull;
    final missing = _profiles != null && profile == null;
    // Like agents: finish or discard the edit before acting on the profile.
    final disabled = busy || profile == null || dirty;
    if (!disabled) {
      widget.session.onScenario(context, 'browser.reset', () => _reset(profile, unlink: true));
    }
    TRNavigationRow danger(String label, String description, void Function(BrowserProfile) action) =>
        TRNavigationRow(
          label: AppText.destructive(label),
          description: Text(description),
          disclosure: false,
          onPressed: disabled ? null : () => action(profile),
        );
    return SettingsPage(
      pattern: Editing(label: l.commonSave, save: _valid ? _save : null, busy: saving),
      heading: SettingsHeading.secondary(profile?.name ?? l.browserProfileLabel, readingColumn: true),
      leading: widget.leading,
      error: error ?? (missing ? l.browserProfileMissing : null),
      retry: retryRead,
      children: [
        if (profile != null || busy) ...[
          _form(l),
          Section.list(
            title: l.browserLogins,
            children: [
              if (profile == null)
                const TRNavigationRow.staticContent(label: LoadingRegion(child: LoadingLine(.5)))
              else if (profile.logins.isEmpty)
                TRNavigationRow.staticContent(label: AppText.secondary(l.browserNoLogins))
              else
                for (final login in profile.logins) _loginRow(context, profile, login),
            ],
          ),
          TRSettingsGroup(
            children: [
              danger(l.browserClearAction, l.browserClearDescription, (p) => _reset(p, unlink: false)),
              danger(l.browserResetAction, l.browserResetDescription, (p) => _reset(p, unlink: true)),
              danger(l.browserDeleteAction, l.browserDeleteDescription, _remove),
            ],
          ),
        ],
      ],
    );
  }
}
