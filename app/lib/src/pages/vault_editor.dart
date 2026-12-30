import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../text_roles.dart';
import '../widgets.dart';

/// Only metadata enters or leaves this dialog. Capsule creation never changes a binding.
Future<SecretInfo?> showVaultEditor(
  BuildContext context,
  AppSession session, {
  SecretInfo? existing,
  CapsuleCredential? credential,
}) async {
  if (existing != null && credential != null) throw ArgumentError('Conflicting Vault editor modes');
  SecretInfo? saved;
  final accepted = await showTREditor<bool>(
    context: context,
    builder: (_) => _VaultEditor(
      api: session.api,
      existing: existing,
      credential: credential,
      onSaved: (info) => saved = info,
    ),
  );
  return accepted == true ? saved : null;
}

class _VaultEditor extends StatefulWidget {
  const _VaultEditor({
    required this.api,
    required this.existing,
    required this.credential,
    required this.onSaved,
  });
  final CoreApi api;
  final SecretInfo? existing;
  final CapsuleCredential? credential;
  final ValueChanged<SecretInfo> onSaved;

  @override
  State<_VaultEditor> createState() => _VaultEditorState();
}

// Validate the whole authority before Uri can normalize paths, escapes or empty ports.
bool _validOrigin(String input) {
  final match = RegExp(r'^(https|tls)://(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9.-]+)(?::([1-9][0-9]{0,4}))?(/?)$')
      .firstMatch(input);
  if (match == null || (int.tryParse(match[3] ?? '') ?? 0) > 65535) return false;
  final tls = match[1] == 'tls';
  final host = match[2]!;
  if (host.startsWith('[')) return !tls && Uri.tryParse(input) != null;
  final labels = host.split('.');
  if (host.length > 253 ||
      labels.any((s) => s.isEmpty || s.length > 63 || s.startsWith('-') || s.endsWith('-'))) {
    return false;
  }
  if (!tls) return true;
  return match[3] != null &&
      match[4]!.isEmpty &&
      !RegExp(r'^(\d+|0x[0-9a-f]*)$').hasMatch(labels.last.toLowerCase());
}

class _Field {
  _Field(this.initial) : name = TextEditingController(text: initial);
  final String initial;
  final TextEditingController name;
  final value = TextEditingController();
  String get key => name.text.trim();
  void dispose() {
    value.clear();
    value.dispose();
    name.dispose();
  }
}

class _VaultEditorState extends State<_VaultEditor> with CommandLane, EditorSubmission {
  String get _initialName => widget.existing?.name ?? widget.credential?.title ?? '';
  String? get _fixedOrigin => widget.existing?.origin ?? widget.credential?.origin;
  late final _name = TextEditingController(text: _initialName);
  late final _origin = TextEditingController(text: _fixedOrigin);
  late String _kind = widget.existing?.kind ?? widget.credential?.kind ?? 'login';
  bool get _login => _kind == 'login';
  late bool _replace = widget.existing == null;
  late List<_Field> _fields = _newFields();

  List<_Field> _newFields() {
    final keys = widget.existing?.fields ?? const <String>[];
    if (_login) {
      final user = keys.firstWhere(const {'username', 'email', 'user'}.contains, orElse: () => 'username');
      return [_Field(user), _Field('password')];
    }
    return [
      for (final key in keys.isEmpty ? ['token'] : keys) _Field(key),
    ];
  }

  @override
  void dispose() {
    _name.dispose();
    _origin.dispose();
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  String? validateSubmission() {
    final l = context.l10n;
    if (_name.text.trim().isEmpty) return l.vaultEditorIncomplete;
    if (_fixedOrigin == null && !_validOrigin(_origin.text.trim())) return l.vaultEditorInvalidOrigin;
    if (!_replace) return null;
    if (!_login && _kind != 'api_token') return l.errorResponse;
    final names = <String>{};
    for (final field in _fields) {
      if (field.key.isEmpty || field.value.text.isEmpty) return l.vaultEditorIncomplete;
      if (!names.add(field.key) || const {'otp', 'totp', 'totp_seed'}.contains(field.key.toLowerCase())) {
        return l.vaultEditorFieldError;
      }
    }
    return null;
  }

  @override
  Future<void> writeSubmission() async {
    final name = _name.text.trim();
    final values = _replace ? {for (final f in _fields) f.key: f.value.text} : null;
    final existing = widget.existing;
    final result = existing == null
        ? await widget.api.createSecret(
            kind: _kind,
            name: name,
            origin: _fixedOrigin ?? _origin.text.trim(),
            fields: values!,
          )
        : await widget.api.updateSecret(existing, name: name, fields: values);
    widget.onSaved(result);
  }

  @override
  void afterSubmission() {
    for (final f in _fields) {
      f.value.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final existing = widget.existing;
    return AppEditor(
      title: Text(existing == null ? l.vaultEditorAdd : l.vaultEditorEdit),
      busy: submitting,
      changed: (_fixedOrigin == null && !_login) || (existing != null && _replace),
      fields: {
        _name: _initialName,
        _origin: _fixedOrigin ?? '',
        if (_replace)
          for (final f in _fields) ...{f.value: '', f.name: f.initial},
      },
      primaryAction: submitAction(l.commonSave),
      content: TRFlowColumn.fields(
        children: [
          if (_fixedOrigin case final origin?)
            AppText.support(
              '${_kind == 'o_auth'
                  ? l.vaultConnectedAccount
                  : _login
                  ? l.mcpSignIn
                  : l.vaultAPIToken} · $origin',
            ),
          if (widget.credential != null) AppText.support(l.requestVaultTlsNotice),
          TRSettingsForm(
            children: [
              TRTextField(
                label: l.commonName,
                controller: _name,
                autofocus: existing == null && _fixedOrigin == null,
              ),
              if (_fixedOrigin == null) ...[
                TRTextField(
                  label: l.vaultEditorOrigin,
                  controller: _origin,
                  placeholder: 'https://example.com',
                  helperText: 'https://example.com:8443 · tls://mail.example.com:993',
                  keyboardType: TextInputType.url,
                ),
                TRSelect<String>.controlled(
                  label: l.environmentType,
                  inlineValue: true,
                  presentation: TRSelectPresentation.adaptive(context),
                  value: _kind,
                  items: [
                    TRSelectItem(value: 'login', label: l.mcpSignIn),
                    TRSelectItem(value: 'api_token', label: l.vaultAPIToken),
                  ],
                  onValueChange: (kind) {
                    if (kind == null || kind == _kind || !mounted || submitting) return;
                    setState(() {
                      for (final f in _fields) {
                        f.dispose();
                      }
                      _kind = kind;
                      _fields = _newFields();
                      clearSubmissionError();
                    });
                  },
                ),
              ],
              if (existing != null && (_login || _kind == 'api_token'))
                TRNavigationRow.staticContent(
                  label: Text(l.vaultEditorReplace),
                  trailing: TRSwitch(
                    checked: _replace,
                    semanticLabel: l.vaultEditorReplace,
                    onCheckedChange: (on) => setState(() {
                      _replace = on;
                      if (!on) {
                        for (final f in _fields) {
                          f.dispose();
                        }
                        _fields = _newFields();
                      }
                      clearSubmissionError();
                    }),
                  ),
                ),
            ],
          ),
          if (_replace) ...[
            if (existing != null) AppText.support(l.vaultReplaceHint(existing.origin)),
            TRSettingsForm(
              children: [
                for (final f in _fields) ...[
                  if (!_login)
                    TRTextField(
                      key: ObjectKey(f.name),
                      label: l.vaultEditorField,
                      controller: f.name,
                      trailingAction: _fields.length == 1
                          ? null
                          : TRFieldAction(
                              icon: LucideIcons.x,
                              label: l.commonRemove,
                              onPressed: () => setState(() {
                                _fields.remove(f);
                                f.dispose();
                                clearSubmissionError();
                              }),
                            ),
                    ),
                  TRTextField(
                    key: ObjectKey(f.value),
                    label: !_login
                        ? l.mcpValue
                        : f.key == 'password'
                        ? l.authPassword
                        : l.vaultUsernameOrEmail,
                    controller: f.value,
                    obscureText: !_login || f.key == 'password',
                    textInputAction: f == _fields.last ? TextInputAction.done : TextInputAction.next,
                    onSubmitted: f == _fields.last ? (_) => submit() : null,
                  ),
                ],
              ],
            ),
            if (!_login)
              TRButton(
                appearance: AppAction.auxiliary,
                onPressed: () => setState(() => _fields.add(_Field(''))),
                child: Text(l.vaultEditorAddField),
              ),
          ],
          if (submissionError case final message?) ErrorAlert(message),
        ],
      ),
    );
  }
}
