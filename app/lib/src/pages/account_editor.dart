import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';

String roleLabel(AppLocalizations l, AccountRole role) =>
    role == AccountRole.admin ? l.accountAdmin : l.accountUser;
String statusLabel(AppLocalizations l, AccountStatus status) =>
    status == AccountStatus.active ? l.statusActive : l.accountDisabled;

class AccountEditor extends StatefulWidget {
  const AccountEditor({
    required this.session,
    required this.onSaved,
    required this.canReset,
    this.leading,
    required this.account,
    required this.profile,
    super.key,
  });
  final AppSession session;
  final VoidCallback onSaved;
  final Widget? leading;
  final bool canReset;
  final AccountInfo? account;
  final bool profile;
  @override
  State<AccountEditor> createState() => _AccountEditorState();
}

class _AccountEditorState extends State<AccountEditor> with CommandLane, SettingsEditorController {
  CoreApi get _api => widget.session.api;
  String? _error;
  bool _finished = false;
  bool _adminBusy = false;
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty =>
      !_finished &&
      (_email.text != (_original?.email ?? '') ||
          _name.text != (_original?.displayName ?? '') ||
          _password.text.isNotEmpty ||
          _role != (_original?.role ?? AccountRole.user) ||
          _status != (_original?.status ?? AccountStatus.active));

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.account);
  }

  late final _original = widget.account;
  late final _email = TextEditingController(text: _original?.email);
  late final _name = TextEditingController(text: _original?.displayName);
  final _password = TextEditingController();
  late AccountRole _role = _original?.role ?? AccountRole.user;
  late AccountStatus _status = _original?.status ?? AccountStatus.active;
  @override
  void dispose() {
    _email.dispose();
    _name.dispose();
    _password.clear();
    _password.dispose();
    super.dispose();
  }

  // Match the server's ASCII address and DNS label limits.
  static final _localPart = RegExp(r"^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+$");
  static final _domainLabel = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
  bool get _validEmail {
    final email = _email.text.trim();
    final at = email.indexOf('@');
    if (email.length > 254 || at < 1 || at > 64) return false;
    final local = email.substring(0, at);
    final labels = email.substring(at + 1).split('.');
    return _localPart.hasMatch(local) &&
        !local.startsWith('.') &&
        !local.endsWith('.') &&
        !local.contains('..') &&
        labels.length > 1 &&
        labels.every(_domainLabel.hasMatch);
  }

  bool get _validName {
    final name = _name.text.trim();
    return name.isNotEmpty && name.runes.length <= 80 && !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(name);
  }

  bool get _validPassword => _original != null || _password.text.runes.length >= 8;
  bool get _valid => _validEmail && _validName && _validPassword;

  final _editedFields = <TextEditingController>{};
  void _edited(TextEditingController field) {
    setState(() {
      _editedFields.add(field);
      _error = null;
    });
  }

  Future<void> _run(Future<void> Function() action, {Future<bool> Function()? confirm}) async {
    await runCommand(
      () async {
        try {
          await action();
        } on ApiException catch (e) {
          if (e.unauthorized) {
            await widget.session.unauthorized();
          } else {
            _error = e.message;
          }
        } on Exception {
          if (mounted) _error = context.l10n.errorResponse;
        }
      },
      confirm: confirm,
      onStart: () {
        _error = null;
        _adminBusy = confirm != null;
      },
      onFinish: () => _adminBusy = false,
    );
  }

  void _save() {
    if (!dirty || saving || ModalRoute.isCurrentOf(context) == false) return;
    if (!_valid) return;
    _run(() async {
      await _write();
      if (!mounted) return;
      _finished = true;
      _password.clear();
      releaseDraft();
      widget.onSaved();
    });
  }

  Future<void> _write() async {
    final account = _original;
    final email = _email.text.trim(), name = _name.text.trim();
    if (widget.profile) {
      await _api.updateProfile(email: email, displayName: name);
    } else if (account == null) {
      await _api.createUser(email: email, displayName: name, role: _role, password: _password.text);
    } else {
      await _api.updateUser(
        account.id,
        email: email == account.email ? null : email,
        displayName: name == account.displayName ? null : name,
        role: _role == account.role ? null : _role,
        status: _status == account.status ? null : _status,
      );
    }
  }

  Future<void> _adminAction(AccountInfo account, {required bool reset}) async {
    if (dirty || saving || (reset && !widget.canReset)) return;
    final l = context.l10n;
    final action = reset ? l.accountIssue : l.accountRevoke;
    String? issued;
    await _run(
      () async {
        if (!reset) {
          await _api.revokeUserSessions(account.id);
          if (mounted) TRToast.show(context, message: l.accountRevoked, variant: TRStatusVariant.success);
          return;
        }
        issued = await _api.issueResetCode(account.id);
      },
      confirm: () =>
          confirmSettingsDanger(context, title: action, description: account.email, action: action),
    );
    final code = issued;
    if (code == null || !mounted || ModalRoute.isCurrentOf(context) == false) return;
    await showTRDialog<void>(
      context: context,
      builder: (dialog) => TRDialog(
        title: Text(l.authResetCode),
        content: TRFlowColumn.fields(
          children: [TRText(account.email), TRText.selectable(code), TRText(l.accountShare)],
        ),
        actions: TRButton(onPressed: () => Navigator.pop(dialog), child: Text(l.windowClose)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final account = _original;
    return SettingsPage(
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        widget.profile
            ? l.accountProfile
            : account == null
            ? l.accountCreate
            : l.accountEdit,
        readingColumn: true,
      ),
      pattern: Editing(
        label: l.commonSave,
        busy: saving,
        showSaveProgress: !_adminBusy,
        dirty: dirty,
        valid: _valid,
        save: _save,
      ),
      error: _error,
      children: [
        TRSettingsForm(
          children: [
            TRTextField(
              label: l.authEmail,
              errorText: _editedFields.contains(_email) && !_validEmail ? l.authInvalidEmail : null,
              onChanged: (_) => _edited(_email),
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
              autofocus: true,
            ),
            TRTextField(
              inlineValue: true,
              label: l.environmentDisplayName,
              errorText: _editedFields.contains(_name) && !_validName ? l.accountInvalidName : null,
              onChanged: (_) => _edited(_name),
              controller: _name,
            ),
          ],
        ),
        if (_original == null)
          TRSettingsForm(
            children: [
              TRTextField(
                label: l.authPassword,
                errorText: _editedFields.contains(_password) && !_validPassword ? l.setupShort : null,
                onChanged: (_) => _edited(_password),
                controller: _password,
                obscureText: true,
              ),
            ],
          ),
        if (_original == null) AppText.support(l.setupLength),
        if (!widget.profile)
          TRSettingsForm(
            children: [
              TRSelect<AccountRole>.controlled(
                inlineValue: true,
                presentation: TRSelectPresentation.adaptive(context),
                label: l.accountRole,
                width: double.infinity,
                value: _role,
                items: [
                  for (final role in AccountRole.values) TRSelectItem(value: role, label: roleLabel(l, role)),
                ],
                onValueChange: (role) {
                  if (role != null) setState(() => _role = role);
                },
              ),
              if (_original != null)
                TRSelect<AccountStatus>.controlled(
                  inlineValue: true,
                  presentation: TRSelectPresentation.adaptive(context),
                  label: l.accountStatus,
                  width: double.infinity,
                  value: _status,
                  items: [
                    for (final status in AccountStatus.values)
                      TRSelectItem(value: status, label: statusLabel(l, status)),
                  ],
                  onValueChange: (status) {
                    if (status != null) setState(() => _status = status);
                  },
                ),
            ],
          ),
        if (!widget.profile && account != null)
          TRSettingsGroup(
            children: [
              settingsDangerRow(
                label: l.accountRevoke,
                busy: saving,
                dirty: dirty,
                onPressed: () => _adminAction(account, reset: false),
              ),
              if (widget.canReset)
                settingsDangerRow(
                  label: l.accountIssue,
                  busy: saving,
                  dirty: dirty,
                  onPressed: () => _adminAction(account, reset: true),
                ),
            ],
          ),
      ],
    );
  }
}
