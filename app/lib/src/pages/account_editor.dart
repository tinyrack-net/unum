import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../widgets.dart';
import '../text_roles.dart';

String roleLabel(AppLocalizations l, AccountRole role) =>
    role == AccountRole.admin ? l.accountAdmin : l.accountUser;
String statusLabel(AppLocalizations l, AccountStatus status) =>
    status == AccountStatus.active ? l.statusActive : l.accountDisabled;

class AccountEditor extends StatefulWidget {
  const AccountEditor({required this.api, required this.account, required this.profile, super.key});
  final CoreApi api;
  final AccountInfo? account;
  final bool profile;
  @override
  State<AccountEditor> createState() => _AccountEditorState();
}

class _AccountEditorState extends State<AccountEditor> with CommandLane, EditorSubmission {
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
    _password.dispose();
    super.dispose();
  }

  TextEditingController? _invalid;
  void _edited(TextEditingController field) {
    if (_invalid != null && _invalid != field) return;
    _invalid = null;
    clearSubmissionError();
  }

  String? _errorFor(TextEditingController field) => _invalid == field ? submissionError : null;
  @override
  String? validateSubmission() {
    _invalid = null;
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(_email.text.trim())) {
      _invalid = _email;
      return context.l10n.authInvalidEmail;
    }
    final name = _name.text.trim();
    if (name.isEmpty || name.runes.length > 80) {
      _invalid = _name;
      return context.l10n.accountInvalidName;
    }
    if (_original == null && _password.text.runes.length < 8) {
      _invalid = _password;
      return context.l10n.setupShort;
    }
    return null;
  }

  @override
  Future<void> writeSubmission() async {
    final account = _original;
    final email = _email.text.trim(), name = _name.text.trim();
    if (widget.profile) {
      await widget.api.updateProfile(email: email, displayName: name);
    } else if (account == null) {
      await widget.api.createUser(email: email, displayName: name, role: _role, password: _password.text);
    } else {
      await widget.api.updateUser(
        account.id,
        email: email == account.email ? null : email,
        displayName: name == account.displayName ? null : name,
        role: _role == account.role ? null : _role,
        status: _status == account.status ? null : _status,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AppEditor(
      title: Text(
        widget.profile
            ? l.accountProfile
            : _original == null
            ? l.accountCreate
            : l.accountEdit,
      ),
      busy: submitting,
      fields: {_email: _original?.email ?? '', _name: _original?.displayName ?? '', _password: ''},
      changed:
          _role != (_original?.role ?? AccountRole.user) ||
          _status != (_original?.status ?? AccountStatus.active),
      primaryAction: submitAction(_original == null ? l.accountCreate : l.commonSave),
      content: TRFlowColumn.pageGroups(
        children: [
          TRSettingsForm(
            children: [
              TRTextField(
                label: l.authEmail,
                errorText: _errorFor(_email),
                onChanged: (_) => _edited(_email),
                controller: _email,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                autofocus: true,
              ),
              TRTextField(
                inlineValue: true,
                label: l.environmentDisplayName,
                errorText: _errorFor(_name),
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
                  errorText: _errorFor(_password),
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
                    for (final role in AccountRole.values)
                      TRSelectItem(value: role, label: roleLabel(l, role)),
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
          if (submissionError case final error? when _invalid == null) ErrorAlert(error),
        ],
      ),
    );
  }
}
