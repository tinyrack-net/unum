import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'provider_form.dart';
import 'provider_models.dart';

/// Edits a saved connection. Names and model settings are saved directly;
/// a new key, sign-in or endpoint is checked first.
class ProviderEditor extends StatefulWidget {
  const ProviderEditor({
    required this.session,
    required this.provider,
    required this.canRemove,
    this.leading,
    this.custom = false,
    super.key,
  });
  final AppSession session;
  final LlmProviderView provider;

  /// The default connection stays until another default is chosen.
  final bool canRemove;
  final Widget? leading;

  /// Opens with "Switch to Custom" already chosen.
  final bool custom;
  @override
  State<ProviderEditor> createState() => _ProviderEditorState();
}

class _ProviderEditorState extends State<ProviderEditor> with CommandLane, SettingsEditorController {
  static const _mutation = 'mutation';
  static const _signIn = 'sign-in';
  LlmProviderView get saved => widget.provider;
  late final name = TextEditingController(text: saved.name);
  late ConnectionForm form = ConnectionForm.saved(saved, custom: widget.custom);
  String? get versionDefault =>
      form.kind == ConnectionKind.account && saved.preset == 'codex' ? saved.codexDefaultVersion : null;
  late final version = TextEditingController(text: saved.codexVersion);
  static final _versionPattern = RegExp(r'^(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}$');
  bool get invalidVersion =>
      versionDefault != null && version.text.isNotEmpty && !_versionPattern.hasMatch(version.text);
  late final inputs = {...saved.modelInputOverrides};
  late final outputs = {...saved.modelOutputOverrides};
  late final windows = {...saved.modelOverrides};
  late final efforts = {...saved.modelEfforts};
  ConnectionIssue? issue;
  bool showErrors = false;

  /// Verified but not saved yet, so a failed save can be retried as it is.
  ConnectionDraft? draft;
  bool _closing = false, _removing = false;
  bool get busy => _closing || commandActive(_mutation);

  @override
  bool get saving => busy;
  bool get _connectionDirty => form.edited || draft != null || form.signIn != null;
  bool get _needsCheck => draft == null && (form.changed || form.signIn != null);
  ConnectionIssue? get _validation => _needsCheck ? form.validate(context.l10n) : null;
  bool get valid => name.text.trim().isNotEmpty && !invalidVersion && _validation == null;
  @override
  bool get dirty =>
      _connectionDirty ||
      form.switched ||
      name.text.trim() != saved.name ||
      version.text != (saved.codexVersion ?? '') ||
      !mapEquals(inputs, saved.modelInputOverrides) ||
      !mapEquals(outputs, saved.modelOutputOverrides) ||
      !mapEquals(windows, saved.modelOverrides) ||
      !mapEquals(efforts, saved.modelEfforts);

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.provider);
  }

  @override
  void dispose() {
    form.dispose();
    name.dispose();
    version.dispose();
    super.dispose();
  }

  void _changed() => setState(() {
    issue = null;
    draft = null;
  });

  void _setCustom(bool custom) {
    final old = form;
    setState(() {
      form = ConnectionForm.saved(saved, custom: custom);
      showErrors = false;
      issue = null;
      draft = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  Future<void> signIn() => runCommand(
    () async {
      final current = form;
      try {
        final url = current.signIn ?? await widget.session.api.startAccount(saved.preset!);
        if (!mounted) return;
        setState(() => current.signIn = url);
        if (!await launchUrl(url, mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank') &&
            mounted) {
          setState(() => issue = ConnectionIssue(context.l10n.mcpCouldNotOpenTheSignInPage));
        }
      } on ApiException catch (e) {
        await _failed(e);
      } on Exception {
        if (mounted) setState(() => issue = ConnectionIssue(context.l10n.mcpCouldNotOpenTheSignInPage));
      }
    },
    key: _signIn,
    onStart: () => issue = null,
  );

  Future<void> editModel(String? id) async {
    final result = await Navigator.of(context).push<ModelTuning>(
      MaterialPageRoute(
        builder: (_) => TRSurface.page(
          child: SafeArea(
            child: ModelTuningEditor(
              confirmProviderExit: confirmExit,
              session: widget.session,
              provider: saved,
              inputs: inputs,
              outputs: outputs,
              windows: windows,
              efforts: efforts,
              model: id,
            ),
          ),
        ),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      final (:model, :input, :output, :window, :effort) = result;
      input == null ? inputs.remove(model) : inputs[model] = input;
      output == null ? outputs.remove(model) : outputs[model] = output;
      window == null ? windows.remove(model) : windows[model] = window;
      effort == null ? efforts.remove(model) : efforts[model] = effort;
    });
  }

  Future<void> _failed(ApiException e, {bool checked = false}) async {
    if (!mounted) return;
    if (e.unauthorized) return widget.session.unauthorized();
    setState(() {
      issue = connectionIssue(context.l10n, checked ? null : form, e);
      if (e.code == 'draft_expired') draft = null;
      if (form.kind == ConnectionKind.account && draft == null) {
        // Sign-in results work once, whatever the outcome. The result field
        // closes with it, so the message belongs to the form.
        form.signIn = null;
        issue = ConnectionIssue(issue!.message);
      }
    });
    form.focusIssue(issue);
  }

  void revealErrors() {
    if (!mounted || busy || commandBusy || !dirty || valid) return;
    setState(() {
      showErrors = true;
      issue = null;
    });
    if (name.text.trim().isEmpty) {
      form.nameFocus.requestFocus();
    } else {
      form.focusIssue(_validation);
    }
  }

  Future<void> save() async {
    if (!mounted || _closing || commandBusy || !dirty) return;
    if (!valid) {
      revealErrors();
      return;
    }
    final codexVersion = versionDefault == null || version.text == (saved.codexVersion ?? '')
        ? null
        : version.text;
    final providerId = saved.id;
    final queries = widget.session.queries;
    final l = context.l10n;
    LlmConnection? connection;
    if (_needsCheck) {
      try {
        connection = form.connection(l);
      } on ConnectionIssue {
        revealErrors();
        return;
      }
    }
    final keep = form.kind != ConnectionKind.account && form.keepCredentials;
    form.callback.clear();
    await runCommand(
      () async {
        final api = widget.session.api;
        try {
          if (connection != null) {
            draft = await api.checkConnection(connection, replace: providerId, keepCredentials: keep);
            if (mounted) form.clearSecrets();
          }
        } on ApiException catch (e) {
          return _failed(e);
        } on Exception {
          if (mounted) issue = ConnectionIssue(l.errorResponse);
          return;
        }
        // Closing the editor during the check abandons the draft.
        if (!mounted) return;
        final title = name.text.trim();
        try {
          final result = await api.updateProvider(
            providerId,
            name: title.isEmpty || title == saved.name ? null : title,
            modelInputOverrides: mapEquals(inputs, saved.modelInputOverrides) ? null : inputs,
            modelOutputOverrides: mapEquals(outputs, saved.modelOutputOverrides) ? null : outputs,
            modelOverrides: mapEquals(windows, saved.modelOverrides) ? null : windows,
            modelEfforts: mapEquals(efforts, saved.modelEfforts) ? null : efforts,
            draftId: draft?.id,
            codexVersion: codexVersion,
          );
          if (codexVersion != null) queries.refreshModels(providerId);
          _close(result);
        } on ApiException catch (e) {
          await _failed(e, checked: true);
        } on Exception {
          if (mounted) issue = ConnectionIssue(l.errorResponse);
        }
      },
      key: _mutation,
      onStart: () {
        _removing = false;
        showErrors = false;
        issue = null;
      },
    );
  }

  Future<void> remove() async {
    if (!mounted || busy || commandBusy || dirty || !widget.canRemove) return;
    await runCommand(
      () async {
        try {
          _close(await widget.session.api.deleteProvider(saved.id));
        } on ApiException catch (e) {
          await _failed(e, checked: true);
        }
      },
      key: _mutation,
      confirm: () => confirmSettingsDanger(
        context,
        title: context.l10n.mcpRemovePrompt(saved.name),
        action: context.l10n.commonRemove,
        description: context.l10n.providerRemoveHint,
      ),
      onStart: () {
        _removing = true;
        issue = null;
      },
    );
  }

  void _close(LlmProviders result) {
    if (!mounted) return;
    _closing = true;
    form.clearSecrets();
    releaseDraft();
    Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final leaving = form.switched && saved.kind != ConnectionKind.custom;
    final preset = form.kind == ConnectionKind.apiKey || form.kind == ConnectionKind.local;
    return PopScope<LlmProviders>(
      canPop: !leaving,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || busy || !leaving) return;
        if (_connectionDirty && !await confirmDiscard(context)) return;
        if (mounted && !busy) _setCustom(false);
      },
      child: SettingsPage(
        leading: widget.leading,
        heading: SettingsHeading.secondary(saved.name, readingColumn: true),
        pattern: Editing(
          label: issue?.retry ?? false ? l.routerRetry : l.commonSave,
          dirty: dirty,
          valid: valid,
          onInvalidSubmit: revealErrors,
          busy: busy || commandActive(_signIn),
          showSaveProgress: !_removing && !commandActive(_signIn),
          save: save,
        ),
        children: [
          ConnectionFields(
            key: ObjectKey(form),
            form: form,
            name: name,
            busy: busy,
            issue: issue ?? (showErrors ? _validation : null),
            showErrors: showErrors,
            onRename: () => setState(() => issue = null),
            onChanged: _changed,
            onSubmit: save,
            onSignIn: signIn,
            signingIn: commandActive(_signIn),
          ),
          if (versionDefault case final defaultValue?)
            TRSettingsForm(
              children: [
                TRTextField(
                  key: const ValueKey('provider-codex-version'),
                  label: l.providerCodexVersion,
                  controller: version,
                  enabled: !busy,
                  placeholder: defaultValue,
                  inlineValue: true,
                  reserveErrorSpace: true,
                  errorText: showErrors && invalidVersion ? l.providerCodexVersionInvalid : null,
                  textInputAction: TextInputAction.done,
                  onChanged: (_) => setState(() => issue = null),
                  onSubmitted: (_) => save(),
                ),
              ],
            ),
          ModelTuningSection(
            inputs: inputs,
            outputs: outputs,
            windows: windows,
            efforts: efforts,
            busy: busy,
            onEdit: editModel,
          ),
          if (preset)
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(l.providerSwitchCustom),
                  enabled: !busy,
                  onPressed: busy ? null : () => _setCustom(true),
                ),
              ],
            ),
          TRSettingsGroup(
            children: [
              settingsDangerRow(
                label: l.commonRemove,
                busy: busy || commandActive(_signIn),
                dirty: dirty,
                onPressed: widget.canRemove ? remove : null,
                description: widget.canRemove ? null : l.providerDefaultLocked,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
