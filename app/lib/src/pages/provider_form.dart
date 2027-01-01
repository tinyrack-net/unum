import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'provider_headers.dart';
import 'provider_options.dart';

String connectionKindLabel(AppLocalizations l, ConnectionKind kind) => switch (kind) {
  ConnectionKind.account => l.providerKindAccount,
  ConnectionKind.apiKey => l.modelKey,
  ConnectionKind.local => l.providerKindLocal,
  ConnectionKind.custom => l.providerCustom,
};

enum ConnectionField { key, address, callback, model, options }

/// A failure and the field it belongs to. Without a field it concerns the
/// whole form. [retry] marks failures the same input can recover from.
class ConnectionIssue implements Exception {
  const ConnectionIssue(this.message, {this.field, this.retry = false});
  final String message;
  final ConnectionField? field;
  final bool retry;
}

/// Input of one connect or edit form, for every kind of connection. Secrets
/// exist only in the text controllers of the open form.
class ConnectionForm {
  ConnectionForm._({
    required this.kind,
    required this.presetId,
    required this.title,
    required this.initialUrl,
    required this.options,
    this.saved,
    this.switched = false,
  });

  ConnectionForm.preset(LlmPreset preset)
    : this._(
        kind: preset.kind,
        presetId: preset.id,
        title: preset.name,
        initialUrl: preset.baseUrl,
        options: ProviderOptions(
          protocol: preset.protocol,
          auth: preset.auth,
          authHeader: preset.authHeader,
          headerTemplates: preset.headerTemplates,
        ),
      );

  ConnectionForm.saved(LlmProviderView provider, {bool custom = false})
    : this._(
        kind: custom ? ConnectionKind.custom : provider.kind,
        presetId: provider.preset,
        title: provider.name,
        initialUrl: provider.baseUrl,
        saved: provider,
        switched: custom,
        options: ProviderOptions(
          protocol: provider.protocol,
          auth: provider.auth,
          authHeader: provider.authHeader,
          headerTemplates: provider.headerTemplates,
          extraBody: provider.extraBody,
        ),
      );

  /// The same endpoint and typed key, with every setting editable.
  ConnectionForm toCustom() {
    final next = ConnectionForm._(
      kind: ConnectionKind.custom,
      presetId: null,
      title: title,
      initialUrl: initialUrl,
      switched: true,
      options: ProviderOptions(
        protocol: options.protocol,
        auth: options.auth,
        authHeader: options.authHeader,
        headerTemplates: options.initialTemplates,
      ),
    );
    next.url.text = url.text;
    next.key.text = key.text;
    key.clear();
    return next;
  }

  final ConnectionKind kind;
  final String? presetId;
  final String title, initialUrl;
  final LlmProviderView? saved;

  /// Opened by "Switch to Custom", which is itself a change to save.
  final bool switched;
  final ProviderOptions options;
  late final url = TextEditingController(text: initialUrl);
  final key = TextEditingController(), callback = TextEditingController();
  final keyFocus = FocusNode(),
      addressFocus = FocusNode(),
      callbackFocus = FocusNode(),
      nameFocus = FocusNode();
  final headers = <ProviderHeader>[];
  bool removeCredentials = false;

  /// The saved key stays write-only: replacing it opens an empty field.
  bool replacingKey = false;
  Uri? signIn;

  bool get requiresKey =>
      kind == ConnectionKind.apiKey || (kind == ConnectionKind.custom && options.usesApiKey);
  bool get showsKey => kind != ConnectionKind.custom || options.auth != 'none' || requiresKey;
  bool get hasKey => saved != null && saved!.keySource != 'none';
  bool get hasSecrets => hasKey || (saved?.headerNames.isNotEmpty ?? false);
  bool get replacing =>
      (showsKey && key.text.trim().isNotEmpty) || headers.any((h) => h.value.text.isNotEmpty);
  bool get addressChanged => url.text.trim() != initialUrl;
  bool get secretsUnbound => hasSecrets && (addressChanged || options.authChanged);
  bool get keepCredentials =>
      hasSecrets && !removeCredentials && !secretsUnbound && (kind == ConnectionKind.custom || !replacing);

  bool get edited =>
      addressChanged || options.changed || replacing || removeCredentials || callback.text.isNotEmpty;

  /// Whether saving needs a new check rather than only new metadata.
  bool get changed => switched || edited;

  /// Text inputs and their opening values, for unsaved-change tracking.
  Map<TextEditingController, String> get fields => {
    url: initialUrl,
    key: '',
    callback: '',
    options.header: options.initialHeader,
    options.body: options.initialBody,
  };

  ConnectionIssue? validate(AppLocalizations l) {
    try {
      connection(l);
      return null;
    } on ConnectionIssue catch (issue) {
      return issue;
    }
  }

  LlmConnection connection(AppLocalizations l) {
    final address = url.text.trim();
    final secret = showsKey ? key.text.trim() : '';
    if (kind == ConnectionKind.account) {
      final result = callback.text.trim();
      if (result.isEmpty) throw ConnectionIssue(l.providerSignInMissing, field: ConnectionField.callback);
      return AccountConnection(presetId!, result);
    }
    if (address.isEmpty) throw ConnectionIssue(l.setupNoUrl, field: ConnectionField.address);
    if (kind == ConnectionKind.local || kind == ConnectionKind.custom) {
      final uri = Uri.tryParse(address);
      if (uri == null || !{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) {
        throw ConnectionIssue(l.authInvalidAddress, field: ConnectionField.address);
      }
    }
    if (requiresKey && secret.isEmpty && !(keepCredentials && hasKey)) {
      throw ConnectionIssue(l.providerKeyMissing, field: ConnectionField.key);
    }
    if (!removeCredentials &&
        hasSecrets &&
        !keepCredentials &&
        (!replacing || (hasKey && headers.isNotEmpty && secret.isEmpty))) {
      throw ConnectionIssue(l.providerCredentialsRequired);
    }
    if (kind != ConnectionKind.custom) {
      return PresetConnection(
        presetId!,
        baseUrl: kind == ConnectionKind.local ? address : null,
        apiKey: secret.isEmpty ? null : secret,
      );
    }
    try {
      return options.connection(
        baseUrl: address,
        apiKey: secret.isEmpty ? null : secret,
        headers: headers,
        keptHeaders: keepCredentials ? saved!.headerNames : const [],
      );
    } on ApiException catch (e) {
      throw ConnectionIssue(e.message, field: ConnectionField.options);
    }
  }

  /// Reveal a field only on submission, never while correcting its contents.
  void focusIssue(ConnectionIssue? issue) {
    if (issue?.field == ConnectionField.options) options.revealIssue();
    final focus = switch (issue?.field) {
      ConnectionField.key => keyFocus,
      ConnectionField.address => addressFocus,
      ConnectionField.callback => callbackFocus,
      _ => null,
    };
    if (focus == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && focus.context != null) focus.requestFocus();
    });
  }

  bool _disposed = false;

  /// Another endpoint or authentication must never receive typed secrets.
  void clearSecrets() {
    key.clear();
    callback.clear();
    for (final h in headers) {
      h.value.clear();
    }
  }

  void dispose() {
    _disposed = true;
    clearSecrets();
    options.dispose();
    for (final c in [url, key, callback]) {
      c.dispose();
    }
    for (final focus in [keyFocus, addressFocus, callbackFocus, nameFocus]) {
      focus.dispose();
    }
    for (final h in headers) {
      h.dispose();
    }
  }
}

/// Only an unsupported listing leads to manual entry. Every other failure
/// names what to correct, and transient ones can be retried as they are.
ConnectionIssue connectionIssue(AppLocalizations l, ConnectionForm? form, ApiException e) => switch (e.code) {
  'key_rejected' when form?.kind == ConnectionKind.account => ConnectionIssue(
    l.providerSignInFailed,
    field: ConnectionField.callback,
  ),
  'key_rejected' when form != null && form.showsKey && (form.options.auth != 'none' || form.requiresKey) =>
    ConnectionIssue(l.providerKeyRejected, field: ConnectionField.key),
  'key_rejected' => ConnectionIssue(l.providerAccessRejected),
  'unreachable' => ConnectionIssue(l.providerUnreachable, retry: true),
  'sign_in_failed' => ConnectionIssue(l.providerSignInFailed, field: ConnectionField.callback),
  'draft_expired' => ConnectionIssue(l.providerDraftExpired),
  _ => ConnectionIssue(e.message, retry: e.connectionFailure),
};

/// Announces a form-level failure and scrolls it into view.
class ConnectionIssueAlert extends StatefulWidget {
  const ConnectionIssueAlert(this.issue, {super.key});
  final ConnectionIssue issue;
  @override
  State<ConnectionIssueAlert> createState() => _ConnectionIssueAlertState();
}

class _ConnectionIssueAlertState extends State<ConnectionIssueAlert> {
  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) Scrollable.ensureVisible(context, alignment: .5);
  });

  @override
  void initState() {
    super.initState();
    _reveal();
  }

  @override
  void didUpdateWidget(ConnectionIssueAlert old) {
    super.didUpdateWidget(old);
    if (old.issue.message != widget.issue.message) _reveal();
  }

  @override
  Widget build(BuildContext context) => TRAlert(
    variant: TRStatusVariant.danger,
    icon: const Icon(LucideIcons.circleAlert),
    title: Text(widget.issue.message),
  );
}

/// The fields of [form], shared by the add flow, first-run setup and editing.
class ConnectionFields extends StatelessWidget {
  const ConnectionFields({
    required this.form,
    required this.busy,
    required this.onChanged,
    required this.onSubmit,
    required this.showErrors,
    required this.onRename,
    this.name,
    this.issue,
    this.onSwitch,
    this.onSignIn,
    this.signingIn = false,
    super.key,
  });
  final ConnectionForm form;
  final bool busy, showErrors;
  final VoidCallback onRename;
  final VoidCallback onChanged, onSubmit;

  /// Shown first when the connection can be named here.
  final TextEditingController? name;
  final ConnectionIssue? issue;
  final VoidCallback? onSwitch, onSignIn;
  final bool signingIn;

  String? _error(ConnectionField field) => issue?.field == field ? issue!.message : null;

  void _destinationChanged() {
    form.clearSecrets();
    onChanged();
  }

  TRTextField? _name(AppLocalizations l) => name == null
      ? null
      : TRTextField(
          inlineValue: true,
          label: l.providerName,
          controller: name,
          focusNode: form.nameFocus,
          reserveErrorSpace: form.saved != null,
          errorText: showErrors && form.saved != null && name!.text.trim().isEmpty
              ? l.requestRequiredField(l.providerName)
              : null,
          enabled: !busy,
          textInputAction: TextInputAction.done,
          onChanged: (_) => onRename(),
          onSubmitted: (_) => onSubmit(),
        );

  Widget _key(AppLocalizations l) {
    final optional = !form.requiresKey;
    if (form.hasKey && !form.replacingKey && !form.secretsUnbound && form.kind != ConnectionKind.custom) {
      return TRNavigationRow(
        key: const ValueKey('provider-replace-key'),
        label: Text(l.modelKey),
        description: Text(l.providerReplaceKey),
        enabled: !busy,
        onPressed: busy
            ? null
            : () {
                form.replacingKey = true;
                onChanged();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (form.keyFocus.context != null) form.keyFocus.requestFocus();
                });
              },
      );
    }
    return TRTextField(
      key: const ValueKey('provider-key'),
      label: optional && !form.hasKey ? l.providerKeyOptional : l.modelKey,
      controller: form.key,
      focusNode: form.keyFocus,
      autofocus: form.kind == ConnectionKind.apiKey && form.saved == null,
      enabled: !busy,
      obscureText: true,
      maxLines: 1,
      autofillHints: const [],
      reserveErrorSpace: true,
      errorText: _error(ConnectionField.key),
      placeholder: form.hasKey && !form.secretsUnbound && !form.removeCredentials ? l.providerSavedKey : null,
      trailingAction: form.replacingKey
          ? TRFieldAction(
              icon: LucideIcons.x,
              label: l.providerKeepKey,
              onPressed: () {
                form.replacingKey = false;
                form.key.clear();
                onChanged();
              },
            )
          : null,
      textInputAction: TextInputAction.done,
      onChanged: (_) => onChanged(),
      onSubmitted: (_) => onSubmit(),
    );
  }

  Widget _address(AppLocalizations l, String label) => TRTextField(
    key: const ValueKey('provider-address'),
    label: label,
    controller: form.url,
    focusNode: form.addressFocus,
    enabled: !busy,
    reserveErrorSpace: true,
    errorText: _error(ConnectionField.address),
    keyboardType: TextInputType.url,
    textInputAction: TextInputAction.done,
    onSubmitted: (_) => onSubmit(),
    onChanged: (_) => _destinationChanged(),
  );

  Widget _remove(AppLocalizations l) => TRNavigationRow.toggle(
    label: Text(l.providerRemoveCredentials),
    checked: form.removeCredentials,
    onChanged: busy
        ? null
        : (value) {
            form.removeCredentials = value;
            onChanged();
          },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final naming = _name(l);
    final offerRemoval =
        form.hasSecrets &&
        (form.secretsUnbound || form.headers.isNotEmpty || form.removeCredentials || form.replacingKey);
    return TRFlowColumn.pageGroups(
      children: [
        ...switch (form.kind) {
          ConnectionKind.account => [
            if (naming != null) TRSettingsForm(children: [naming]),
            TRFlowColumn.related(
              children: [
                TRSettingsForm(
                  children: [
                    TRNavigationRow(
                      disclosure: false,
                      enabled: !busy && !signingIn,
                      onPressed: busy || signingIn ? null : onSignIn,
                      label: Text(
                        form.saved == null || form.signIn != null ? l.providerOpenSignIn : l.mcpSignInAgain,
                      ),
                      trailing: signingIn
                          ? TRSpinner(label: l.demoLoading)
                          : form.saved == null || form.signIn != null
                          ? const Icon(LucideIcons.externalLink)
                          : null,
                    ),
                    if (form.saved == null || form.signIn != null)
                      TRTextField(
                        key: const ValueKey('provider-callback'),
                        label: l.accountProviderCallback,
                        controller: form.callback,
                        focusNode: form.callbackFocus,
                        enabled: !busy,
                        obscureText: true,
                        maxLines: 1,
                        autofillHints: const [],
                        reserveErrorSpace: true,
                        errorText: _error(ConnectionField.callback),
                        textInputAction: TextInputAction.done,
                        onChanged: (_) => onChanged(),
                        onSubmitted: (_) => onSubmit(),
                      ),
                  ],
                ),
                if (form.saved == null || form.signIn != null)
                  AppText.support(
                    form.presetId == 'codex' ? l.accountProviderCodexHint : l.accountProviderClaudeHint,
                  ),
              ],
            ),
          ],
          ConnectionKind.apiKey => [
            TRSettingsForm(
              children: [
                ?naming,
                _key(l),
                TRNavigationRow.staticContent(
                  key: const ValueKey('provider-endpoint'),
                  label: Text(l.providerEndpoint),
                  description: Text(form.initialUrl),
                ),
              ],
            ),
          ],
          ConnectionKind.local => [
            TRSettingsForm(
              children: [?naming, _address(l, l.providerAddress), _key(l), if (offerRemoval) _remove(l)],
            ),
          ],
          ConnectionKind.custom => [
            Section.list(
              title: l.mcpConnection,
              children: [
                ?naming,
                _address(l, l.modelUrl),
                providerProtocolField(context, options: form.options, busy: busy, onChanged: onChanged),
              ],
            ),
            TRFlowColumn.related(
              children: [
                Section.list(
                  title: l.providerAuthentication,
                  children: [
                    ...providerAuthFields(
                      context,
                      options: form.options,
                      busy: busy,
                      showErrors: showErrors,
                      onSubmit: onSubmit,
                      onAuthChanged: _destinationChanged,
                    ),
                    if (form.showsKey) _key(l),
                    if (offerRemoval) _remove(l),
                  ],
                ),
                if (form.hasKey && form.keepCredentials && form.showsKey) AppText.support(l.providerKeeping),
              ],
            ),
            Section.list(
              key: const ValueKey('provider-advanced'),
              title: l.providerAdvanced,
              children: providerRequestFields(
                context,
                options: form.options,
                headers: form.headers,
                keptHeaders: form.keepCredentials ? form.saved!.headerNames : const [],
                showErrors: showErrors,
                onSubmit: onSubmit,
                busy: busy,
                onChanged: onChanged,
              ),
            ),
          ],
        },
        if (issue case final issue? when issue.field == null) ConnectionIssueAlert(issue),
        if (onSwitch case final change?)
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(l.providerSwitchCustom),
                enabled: !busy,
                onPressed: busy ? null : change,
              ),
            ],
          ),
      ],
    );
  }
}
