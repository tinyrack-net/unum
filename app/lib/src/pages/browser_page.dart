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
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'settings_page.dart' show SettingsCategory;

// Match the browser workspace's Unicode alphanumeric and scalar-count rules.
final _profileName = RegExp(r'^[\p{Alphabetic}\p{N}_-]{1,32}$', unicode: true);

class BrowserSettings extends StatefulWidget {
  const BrowserSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  State<BrowserSettings> createState() => _BrowserSettingsState();
}

class _BrowserSettingsState extends State<BrowserSettings> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;

  final _name = TextEditingController();
  List<BrowserProfile> _profiles = [];
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    _profiles = await widget.session.api.browserProfiles();
  }

  @override
  void initState() {
    super.initState();
    runRead(_load);
    widget.session.onScenario(context, 'browser.reset', _reset);
  }

  String? _nameError(AppLocalizations l, String name) {
    if (name.isEmpty) return null;
    if (!_profileName.hasMatch(name)) return l.browserNameHelp;
    return _profiles.any((p) => p.name == name) ? l.browserNameTaken : null;
  }

  bool get _atLimit => _profiles.length >= 32;

  Future<void> _create() async {
    final name = _name.text.trim();
    if (busy || _profiles.isEmpty || _atLimit || name.isEmpty || _nameError(context.l10n, name) != null) {
      return;
    }
    await runThenRead(() async {
      await widget.session.api.addBrowserProfile(name);
      if (mounted) _name.clear();
    }, _load);
  }

  Widget _creation(BuildContext context) {
    final l = context.l10n;
    if (_atLimit) return AppText.support(l.browserProfileLimit);
    return ValueListenableBuilder(
      valueListenable: _name,
      builder: (context, value, _) {
        final name = value.text.trim();
        final issue = _nameError(l, name);
        final enabled = !busy && _profiles.isNotEmpty;
        final valid = enabled && name.isNotEmpty && issue == null;
        return TRFlowColumn.group(
          children: [
            TRTextField(
              controller: _name,
              enabled: enabled,
              label: l.browserNewProfile,
              errorText: issue,
              helperText: issue == null ? l.browserNameHelp : null,
              onSubmitted: valid ? (_) => _create() : null,
            ),
            TRActionGroup(
              alignment: WrapAlignment.end,
              children: [
                TRButton(
                  intent: AppAction.commit,
                  onPressed: valid ? _create : null,
                  child: Text(l.browserAddProfile),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Future<void> _rename(String profile) async {
    final l = context.l10n;
    final next = await showTREditor<String>(
      context: context,
      builder: (_) => _ProfileEditor(profile, _nameError),
    );
    if (next == null || !mounted) return;
    await runThenRead(() async {
      try {
        await widget.session.api.renameBrowserProfile(profile, next);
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
    }, _load);
  }

  Widget _loginRow(BuildContext context, String profile, ProfileLogin login) {
    final named = login.name != login.origin;
    final label = context.l10n.browserUnlink;
    final disconnect = busy ? null : () => _unlink(profile, login);
    return TRNavigationRow.staticContent(
      label: Text(named ? login.name : profile),
      description: Text(named ? '$profile\n${login.origin}' : login.origin),
      trailing: TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width)
          ? TRIconButton(
              label: label,
              icon: const Icon(LucideIcons.unlink),
              appearance: AppAction.inlineRemoval,
              intent: AppAction.destructive,
              onPressed: disconnect,
            )
          : TRButton(
              appearance: AppAction.inlineRemoval,
              intent: AppAction.destructive,
              onPressed: disconnect,
              child: Text(label),
            ),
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
      await runThenRead(() => widget.session.api.deleteBrowserProfile(profile), _load);
    }
  }

  Future<void> _reset() async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.browserResetTitle,
      action: l.browserResetAction,
      description: l.browserResetWarning,
    );
    if (!approved || !mounted) return;
    await run(() async {
      await widget.session.api.resetBrowser();

      if (mounted) {
        TRToast.show(context, message: context.l10n.browserResetDone, variant: TRStatusVariant.success);
      }
    });
  }

  @override
  Widget build(BuildContext context) => SettingsPage(
    pattern: const Preferences(),
    heading: const SettingsHeading.category(SettingsCategory.browser),
    leading: widget.leading,
    error: error,
    retry: retryRead,
    children: [
      if (_profiles.isNotEmpty || busy) ...[
        Section.list(
          title: context.l10n.browserProfiles,
          description: context.l10n.browserPolicy,
          children: [
            if (_profiles.isEmpty)
              const TRNavigationRow.staticContent(label: LoadingRegion(child: LoadingLine(.3))),
            for (final profile in _profiles)
              TRNavigationRow.staticContent(
                label: Text(profile.name),
                trailing: profile.name == 'default'
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: TRLayoutGap.action,
                        children: [
                          TRIconButton(
                            appearance: AppAction.auxiliary,
                            icon: const Icon(LucideIcons.pencil),
                            label: context.l10n.browserRename,
                            onPressed: busy ? null : () => _rename(profile.name),
                          ),
                          TRButton(
                            onPressed: busy ? null : () => _remove(profile.name),
                            appearance: AppAction.inlineRemoval,
                            intent: AppAction.destructive,
                            child: Text(context.l10n.commonDelete),
                          ),
                        ],
                      ),
              ),
          ],
        ),
        _creation(context),
        Section.list(
          title: context.l10n.browserLogins,
          children: [
            if (_profiles.isEmpty)
              const TRNavigationRow.staticContent(label: LoadingRegion(child: LoadingLine(.5)))
            else if (_profiles.every((p) => p.logins.isEmpty))
              TRNavigationRow.staticContent(label: AppText.secondary(context.l10n.browserNoLogins)),
            for (final profile in _profiles)
              for (final login in profile.logins) _loginRow(context, profile.name, login),
          ],
        ),
      ],
      TRSettingsGroup(
        children: [
          TRNavigationRow(
            label: AppText.destructive(context.l10n.browserResetAction),
            disclosure: false,
            onPressed: busy ? null : _reset,
          ),
        ],
      ),
    ],
  );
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
