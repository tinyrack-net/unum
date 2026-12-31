import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'settings_page.dart' show SettingsCategory, SettingsUp;
import 'vault_page.dart' show VaultUsageSection, removeVaultSecret;

/// Only metadata leaves this page. Capsule creation never changes a binding.
Future<SecretInfo?> showVaultEditor(
  BuildContext context,
  AppSession session, {
  SecretInfo? existing,
  CapsuleCredential? credential,
  bool allowDelete = true,
}) async {
  if (existing != null && credential != null) throw ArgumentError('Conflicting Vault editor modes');
  return Navigator.of(context).push<SecretInfo>(
    MaterialPageRoute(
      builder: (_) => TRSurface.page(
        child: SafeArea(
          child: VaultEditorPage(
            session: session,
            existing: existing,
            credential: credential,
            allowDelete: allowDelete,
            leading: const SettingsUp(),
          ),
        ),
      ),
    ),
  );
}

class VaultEditorPage extends StatefulWidget {
  const VaultEditorPage({
    required this.session,
    this.existing,
    this.credential,
    this.leading,
    this.allowDelete = true,
    this.onSaved,
    super.key,
  }) : assert(existing == null || credential == null);
  final AppSession session;
  final SecretInfo? existing;
  final CapsuleCredential? credential;
  final Widget? leading;
  final bool allowDelete;
  final ValueChanged<SecretInfo>? onSaved;

  @override
  State<VaultEditorPage> createState() => _VaultEditorState();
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
  _Field(String initial) : name = TextEditingController(text: initial);
  final TextEditingController name;
  final value = TextEditingController();
  String get key => name.text.trim();
  void dispose() {
    value.clear();
    value.dispose();
    name.dispose();
  }
}

class _VaultEditorState extends State<VaultEditorPage> with CommandLane, SettingsEditorController {
  String? _error;
  bool _finished = false;
  bool _deleting = false;
  bool get _routed => widget.onSaved != null;
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty {
    if (_finished) return false;
    if (_name.text != _initialName) return true;
    if (widget.existing != null) return _replace || _origin.text != _initialOrigins;
    if (_origin.text != _initialOrigins || _kind != _initialKind) return true;
    if (!_login && (_fields.length != 1 || _fields.single.name.text != 'token')) return true;
    return _fields.any((field) => field.value.text.isNotEmpty);
  }

  @override
  void initState() {
    super.initState();
    if (_routed) protect(widget.session, SettingsDraft.vault);
  }

  void _changed(String _) => setState(() => _error = null);

  String get _initialName => widget.existing?.name ?? widget.credential?.title ?? '';
  bool get _fixed => widget.credential != null || _kind == 'o_auth';
  String get _initialOrigins =>
      (widget.existing?.origins ?? widget.credential?.origins ?? const <String>[]).join('\n');
  List<String> get _origins =>
      _origin.text.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  late final _name = TextEditingController(text: _initialName);
  late final _origin = TextEditingController(text: _initialOrigins);
  String get _initialKind => widget.existing?.kind ?? widget.credential?.kind ?? 'login';
  late String _kind = _initialKind;
  bool get _login => _kind == 'login';
  late bool _replace = widget.existing == null;
  late List<_Field> _fields = _newFields();

  List<_Field> _newFields() {
    final keys = widget.existing?.fields ?? widget.credential?.fields ?? const <String>[];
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

  ({TextEditingController field, String message})? _validate() {
    final l = context.l10n;
    if (_name.text.trim().isEmpty) return (field: _name, message: l.vaultEditorIncomplete);
    final seen = <String>{};
    if (!_fixed &&
        _origins.any(
          (value) => !_validOrigin(value) || !seen.add(Uri.parse(value).replace(path: '').toString()),
        )) {
      return (field: _origin, message: l.vaultEditorInvalidOrigin);
    }
    if (!_replace) return null;
    if (!_login && _kind != 'api_token') return (field: _name, message: l.errorResponse);
    final names = <String>{};
    for (final field in _fields) {
      if (field.key.isEmpty) return (field: field.name, message: l.vaultEditorIncomplete);
      if (!names.add(field.key) || const {'otp', 'totp', 'totp_seed'}.contains(field.key.toLowerCase())) {
        return (field: field.name, message: l.vaultEditorFieldError);
      }
      if (field.value.text.isEmpty) return (field: field.value, message: l.vaultEditorIncomplete);
    }
    return null;
  }

  void _save() {
    if (!dirty || saving || ModalRoute.isCurrentOf(context) == false || _validate() != null) return;
    _write(() async {
      final name = _name.text.trim();
      final values = _replace ? {for (final f in _fields) f.key: f.value.text} : null;
      final existing = widget.existing;
      final session = widget.session;
      final result = existing == null
          ? await session.api.createSecret(kind: _kind, name: name, origins: _origins, fields: values!)
          : await session.api.updateSecret(
              existing,
              name: name,
              origins: _origin.text == _initialOrigins ? null : _origins,
              fields: values,
            );
      session.queries.invalidate([Queries.secrets]);
      return result;
    });
  }

  void _delete() {
    if (!widget.allowDelete || dirty || _finished || saving || ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    final existing = widget.existing!;
    _write(() async {
      if (!await removeVaultSecret(context, widget.session, existing)) return null;
      return existing;
    }, deleting: true);
  }

  // Share one command lane across Save, keyboard submission and deletion.
  Future<void> _write(Future<SecretInfo?> Function() action, {bool deleting = false}) async {
    await runCommand(
      () async {
        SecretInfo? result;
        try {
          result = await action();
        } on ApiException catch (e) {
          _error = e.message;
        } on Exception {
          if (mounted) _error = context.l10n.errorResponse;
        } finally {
          if (mounted && !deleting) {
            for (final f in _fields) {
              f.value.clear();
            }
          }
        }
        if (result == null || !mounted) return;
        _finished = true;
        releaseDraft();
        if (!_routed) {
          Navigator.pop(context, deleting ? null : result);
        } else if (deleting) {
          context.go(Routes.settingsCategory(SettingsCategory.vault));
        } else {
          widget.onSaved!(result);
        }
      },
      onStart: () {
        _error = null;
        _deleting = deleting;
      },
      onFinish: () => _deleting = false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final existing = widget.existing;
    final issue = _validate();
    String? errorFor(TextEditingController field) => dirty && issue?.field == field ? issue?.message : null;
    final page = SettingsPage(
      leading: widget.leading,
      heading: SettingsHeading.secondary(existing?.name ?? l.vaultEditorAdd, readingColumn: true),
      pattern: Editing(
        label: l.commonSave,
        busy: saving,
        showSaveProgress: !_deleting,
        dirty: dirty,
        valid: issue == null,
        save: _save,
      ),
      error: _error,
      children: [
        if (existing != null || widget.credential != null)
          AppText.support(
            '${_kind == 'o_auth'
                ? l.vaultConnectedAccount
                : _login
                ? l.mcpSignIn
                : l.vaultAPIToken}${_fixed && _initialOrigins.isNotEmpty ? ' · $_initialOrigins' : ''}',
          ),
        if (widget.credential != null) AppText.support(l.requestVaultTlsNotice),
        TRSettingsForm(
          children: [
            TRTextField(
              label: l.commonName,
              inlineValue: true,
              onChanged: _changed,
              controller: _name,
              errorText: errorFor(_name),
              textInputAction: _replace ? TextInputAction.next : TextInputAction.done,
              onSubmitted: _replace ? null : (_) => _save(),
              autofocus: existing == null && !_fixed,
            ),
            if (!_fixed)
              TRTextField(
                label: l.vaultEditorOrigin,
                onChanged: _changed,
                controller: _origin,
                errorText: errorFor(_origin),
                placeholder: 'https://example.com',
                helperText: l.vaultOriginsHint,
                keyboardType: TextInputType.multiline,
                maxLines: 5,
                textInputAction: TextInputAction.newline,
              ),
            if (existing == null && !_fixed) ...[
              TRSelect<String>.controlled(
                label: l.vaultKind,
                inlineValue: true,
                presentation: TRSelectPresentation.adaptive(context),
                value: _kind,
                items: [
                  TRSelectItem(value: 'login', label: l.mcpSignIn),
                  TRSelectItem(value: 'api_token', label: l.vaultAPIToken),
                ],
                onValueChange: (kind) {
                  if (kind == null || kind == _kind || !mounted || saving) return;
                  setState(() {
                    for (final f in _fields) {
                      f.dispose();
                    }
                    _kind = kind;
                    _fields = _newFields();
                    _error = null;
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
                    _error = null;
                  }),
                ),
              ),
          ],
        ),
        if (_replace) ...[
          if (existing != null) AppText.support(l.vaultReplaceHint(existing.name)),
          TRSettingsForm(
            children: [
              for (final f in _fields) ...[
                if (!_login)
                  TRTextField(
                    key: ObjectKey(f.name),
                    label: l.vaultEditorField,
                    onChanged: _changed,
                    controller: f.name,
                    textInputAction: TextInputAction.next,
                    errorText: errorFor(f.name),
                    trailingAction: _fields.length == 1
                        ? null
                        : TRFieldAction(
                            icon: LucideIcons.x,
                            label: l.commonRemove,
                            onPressed: () => setState(() {
                              _fields.remove(f);
                              f.dispose();
                              _error = null;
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
                  onChanged: _changed,
                  controller: f.value,
                  errorText: errorFor(f.value),
                  obscureText: !_login || f.key == 'password',
                  textInputAction: f == _fields.last ? TextInputAction.done : TextInputAction.next,
                  onSubmitted: f == _fields.last ? (_) => _save() : null,
                ),
              ],
            ],
          ),
          if (!_login)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: () => setState(() {
                _fields.add(_Field(''));
                _error = null;
              }),
              child: Text(l.vaultEditorAddField),
            ),
        ],
        if (existing != null)
          VaultUsageSection(
            session: widget.session,
            secret: existing,
            allowDelete: widget.allowDelete,
            busy: saving,
            dirty: dirty,
            onDelete: saving || dirty || _finished ? null : _delete,
          ),
      ],
    );
    if (_routed) return page;
    return PopScope<SecretInfo>(
      canPop: !saving && !dirty,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || saving) return;
        if (await confirmExit() && context.mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context);
        }
      },
      child: page,
    );
  }
}
