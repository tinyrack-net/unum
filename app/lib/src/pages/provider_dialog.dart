import '../action_roles.dart';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:intl/intl.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import '../chat/model_effort.dart' show effortLabel;
import 'provider_effort.dart';
import 'provider_headers.dart';
import 'provider_options.dart';
import 'provider_window.dart';

class ProviderDialog extends StatefulWidget {
  const ProviderDialog({
    required this.session,
    required this.presets,
    this.provider,
    this.canRemove = false,
    super.key,
  });
  final AppSession session;
  final List<LlmPreset> presets;
  final LlmProviderView? provider;
  final bool canRemove;
  @override
  State<ProviderDialog> createState() => _ProviderDialogState();
}

class _ProviderDialogState extends State<ProviderDialog> with CommandLane {
  LlmProviderView? get saved => widget.provider;
  // A server upgrade can retire a preset without removing its saved providers.
  late final presets = [
    ...widget.presets,
    if (!widget.presets.any((p) => p.id == 'custom'))
      LlmPreset.fromJson({'id': 'custom', 'name': 'Custom', 'base_url': ''}),
    if (saved != null && saved!.preset != 'custom' && !widget.presets.any((p) => p.id == saved!.preset))
      LlmPreset.fromJson({'id': saved!.preset, 'name': saved!.preset, 'base_url': saved!.baseUrl}),
  ];
  late LlmPreset preset = presets.firstWhere((p) => p.id == (saved?.preset ?? 'custom'));
  late ProviderOptions options = ProviderOptions(preset, saved);
  bool removeCredentials = false;
  late final name = TextEditingController(text: saved?.name);
  late final url = TextEditingController(text: saved?.baseUrl ?? preset.baseUrl);
  late final model = TextEditingController(text: saved?.model);
  final keyField = TextEditingController();
  final headers = <ProviderHeader>[];
  static const _mutation = 'mutation';
  static const _lookup = 'models';
  bool _closing = false;
  int _modelGeneration = 0;
  bool get busy => _closing || commandActive(_mutation);
  bool get loading => commandActive(_lookup);
  bool manual = false;
  bool get canLoad =>
      saved != null && !replacing && !urlChanged && !options.lookupChanged && !removeCredentials;
  late final overrides = <String, int>{...?saved?.modelOverrides};
  late final efforts = <String, String>{...?saved?.modelEfforts};
  bool get effortsChanged => !mapEquals(efforts, saved?.modelEfforts ?? const <String, String>{});
  bool get limitsChanged => !mapEquals(overrides, saved?.modelOverrides ?? const <String, int>{});
  String? error;
  String? _modelNotice;
  final _errorKey = GlobalKey();

  void _showError(String message) {
    setState(() {
      _modelNotice = null;
      error = message;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || error == null || ModalRoute.isCurrentOf(context) == false) return;
      final target = _errorKey.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }

  List<String> models = [];
  bool get hasKey => saved != null && saved!.keySource != 'none';
  bool get hasSecrets => hasKey || (saved?.headerNames.isNotEmpty ?? false);
  bool get replacing => keyField.text.trim().isNotEmpty || headers.isNotEmpty;
  bool get urlChanged => saved != null && url.text.trim() != saved!.baseUrl;

  @override
  void dispose() {
    options.dispose();
    for (final c in [name, url, model, keyField]) {
      c.dispose();
    }
    for (final h in headers) {
      h.dispose();
    }
    super.dispose();
  }

  void changePreset(String? id) {
    if (id == null || id == preset.id) return;
    setState(() {
      final next = presets.firstWhere((p) => p.id == id);
      if (name.text.trim().isEmpty || name.text == preset.name) name.text = next.name;
      _credentialsChanged();
      manual = false;
      preset = next;
      options.dispose();
      options = ProviderOptions(next);
      url.text = preset.baseUrl;
      model.clear();
      overrides.clear();
      efforts.clear();
      keyField.clear();
      for (final h in headers) {
        h.dispose();
      }
      headers.clear();
      error = null;
    });
  }

  void _credentialsChanged() {
    _modelGeneration++;
    models = [];
    _modelNotice = null;
    if (model.text.isNotEmpty) manual = true;
    error = null;
  }

  void _destinationChanged() => setState(() {
    _credentialsChanged();
    keyField.clear();
    for (final h in headers) {
      h.value.clear();
    }
  });

  PutLlmProvider? _input({bool lookup = false}) {
    final key = keyField.text.trim();
    final keep = hasSecrets && !replacing && !removeCredentials;
    if ((keep && (urlChanged || options.authChanged)) ||
        (!removeCredentials && hasKey && headers.isNotEmpty && key.isEmpty)) {
      _showError(context.l10n.providerCredentialsRequired);
      return null;
    }
    try {
      return options.input(
        name: name.text.trim().isEmpty ? preset.name : name.text.trim(),
        preset: preset.id,
        baseUrl: url.text.trim(),
        model: lookup ? '' : model.text.trim(),
        apiKey: key.isEmpty ? null : key,
        headers: headers,
        keepCredentials: keep,
        savedHeaders: saved?.headerNames ?? const [],
        modelOverrides: limitsChanged ? overrides : null,
        modelEfforts: effortsChanged ? efforts : null,
      );
    } on ApiException catch (e) {
      _showError(e.message);
      return null;
    }
  }

  Future<void> load() async {
    if (!mounted || busy || (saved != null && !canLoad)) return;
    // Unsaved connections must never use a saved provider or the server key.
    PutLlmProvider? draft;
    if (saved == null) {
      if (url.text.trim().isEmpty) {
        _showError(context.l10n.providerAddressNeeded);
        return;
      }
      draft = _input(lookup: true);
      if (draft == null) return;
    }
    await runCommand(
      () async {
        final generation = _modelGeneration;
        final session = widget.session;
        bool current() => mounted && generation == _modelGeneration && (saved == null || canLoad);
        try {
          final result = draft == null
              ? await session.queries.fetch(session.queries.models(saved!.id))
              : await session.api.models(provider: draft, useServerKey: false);
          if (!current()) return;
          setState(() {
            models = result.toSet().toList();
            if (models.isEmpty) {
              manual = true;
              _modelNotice = context.l10n.providerNoModels;
            } else {
              manual = model.text.isNotEmpty && !models.contains(model.text);
            }
          });
        } on ApiException catch (e) {
          if (e.unauthorized) {
            await session.unauthorized();
          } else if (current()) {
            setState(() {
              manual = true;
              _modelNotice = context.l10n.providerListFailed;
            });
          }
        }
      },
      key: _lookup,
      onStart: () => error = _modelNotice = null,
    );
  }

  Future<void> editLimit([String? id]) async {
    final current = model.text.trim();
    final result = await showTREditor<(String, int?)>(
      context: context,
      builder: (_) => ProviderWindowEditor(
        initialModel: id ?? (overrides.containsKey(current) ? '' : current),
        overrides: overrides,
        automatic: canLoad ? saved!.automaticWindows : const {},
        models: {if (current.isNotEmpty) current, if (canLoad) ...models},
        discover: id == null && canLoad && models.isEmpty ? discover : null,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      final (modelId, window) = result;
      if (window == null) {
        overrides.remove(modelId);
      } else {
        overrides[modelId] = window;
      }
    });
  }

  Future<void> editEffort([String? id]) async {
    final current = model.text.trim();
    final result = await showTREditor<(String, String?)>(
      context: context,
      builder: (_) => ProviderEffortEditor(
        session: widget.session,
        provider: canLoad ? saved!.id : null,
        initialModel: id ?? (efforts.containsKey(current) ? '' : current),
        efforts: efforts,
        models: {if (current.isNotEmpty) current, ...models},
      ),
    );
    if (result == null || !mounted) return;
    final (modelId, level) = result;
    setState(() => level == null ? efforts.remove(modelId) : efforts[modelId] = level);
  }

  Future<List<String>> discover() async {
    final queries = widget.session.queries;
    try {
      return await queries.fetch(queries.models(saved!.id), staleTime: const Duration(minutes: 5));
    } on ApiException catch (e) {
      if (e.unauthorized && mounted) await widget.session.unauthorized();
      rethrow;
    }
  }

  bool _removing = false;
  Future<void> _mutate(Future<void> Function() task, {Future<bool> Function()? confirm}) async {
    if (_closing) return;
    await runCommand(
      task,
      key: _mutation,
      confirm: confirm,
      onStart: () {
        _removing = confirm != null;
        _modelGeneration++;
      },
    );
  }

  Future<void> remove() {
    final provider = saved!;
    return _mutate(
      () => submit(() => widget.session.api.deleteProvider(provider.id)),
      confirm: () => confirmSettingsDanger(
        context,
        title: context.l10n.mcpRemovePrompt(provider.name),
        action: context.l10n.commonRemove,
        description: context.l10n.providerRemoveHint,
      ),
    );
  }

  Future<void> save() => _mutate(() async {
    if ([name, url, model].any((c) => c.text.trim().isEmpty)) {
      if (model.text.isEmpty && models.isEmpty) manual = true;
      _showError(context.l10n.providerRequired);
      return;
    }
    final input = _input();
    if (input == null) return;
    await submit(() => widget.session.api.saveProvider(input, id: saved?.id));
  });

  Future<void> submit(Future<LlmProviders> Function() action) async {
    setState(() => error = null);
    try {
      final result = await action();
      if (!mounted) return;
      _closing = true;
      Navigator.pop(context, result);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        _showError(e.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    final keepKeyHint =
        hasKey &&
        !removeCredentials &&
        !options.authChanged &&
        !urlChanged &&
        headers.isEmpty &&
        saved!.headerNames.isEmpty &&
        options.auth != 'none';
    return AppEditor(
      title: Text(saved == null ? context.l10n.providerAdd : context.l10n.providerEdit),
      content: TRFlowColumn.sections(
        children: [
          Section.list(
            title: l.mcpConnection,
            children: [
              if (saved == null)
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  label: l.modelProvider,
                  inlineValue: true,
                  width: double.infinity,
                  value: preset.id,
                  enabled: !busy,
                  items: [
                    for (final p in presets)
                      TRSelectItem(
                        value: p.id,
                        label: p.id == 'custom' ? context.l10n.providerCustom : p.name,
                      ),
                  ],
                  onValueChange: changePreset,
                ),
              TRTextField(
                inlineValue: true,
                label: context.l10n.providerName,
                controller: name,
                textInputAction: TextInputAction.next,
                enabled: !busy,
              ),
              TRTextField(
                label: context.l10n.modelUrl,
                controller: url,
                enabled: !busy,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                onChanged: (_) => _destinationChanged(),
              ),
              providerProtocolField(
                context,
                options: options,
                busy: busy,
                onChanged: () => setState(_credentialsChanged),
              ),
            ],
          ),
          TRFlowColumn.related(
            children: [
              Section.list(
                title: l.providerAuthentication,
                children: [
                  ...providerAuthFields(
                    context,
                    options: options,
                    busy: busy,
                    onAuthChanged: _destinationChanged,
                  ),
                  if (options.auth != 'none')
                    TRTextField(
                      label: context.l10n.modelKey,
                      controller: keyField,
                      onChanged: (_) => setState(_credentialsChanged),
                      textInputAction: TextInputAction.next,
                      enabled: !busy,
                      obscureText: true,
                      maxLines: 1,
                      placeholder: options.auth == 'bearer'
                          ? (keepKeyHint ? l.providerSavedKey : l.providerBearer)
                          : null,
                    ),
                  if (hasSecrets &&
                      (options.authChanged || urlChanged || headers.isNotEmpty || removeCredentials))
                    TRNavigationRow.toggle(
                      label: Text(l.providerRemoveCredentials),
                      checked: removeCredentials,
                      onChanged: busy
                          ? null
                          : (value) => setState(() {
                              removeCredentials = value;
                              _credentialsChanged();
                            }),
                    ),
                ],
              ),
              if (keepKeyHint) AppText.support(l.providerKeeping),
              if (hasSecrets && (saved!.headerNames.isNotEmpty || headers.isNotEmpty))
                AppText.support(
                  context.l10n.providerSecretsWarning(
                    [if (hasKey) context.l10n.modelKey, ...saved!.headerNames].join(', '),
                  ),
                ),
            ],
          ),
          Section.list(
            title: l.modelName,
            children: [
              if (models.isNotEmpty && !manual)
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  width: double.infinity,
                  label: l.modelAvailable,
                  placeholder: l.modelChoose,
                  searchPlaceholder: l.modelSearch,
                  noResultsText: l.modelNoResults,
                  searchable: true,
                  enabled: !busy,
                  value: models.contains(model.text) ? model.text : null,
                  items: [for (final id in models) TRSelectItem(value: id, label: id)],
                  onValueChange: (v) {
                    if (v == null) return;
                    setState(() {
                      model.text = v;
                      error = null;
                    });
                  },
                )
              else if (saved != null || manual || model.text.isNotEmpty)
                TRTextField(
                  label: l.modelIdentifier,
                  enabled: !busy,
                  controller: model,
                  textInputAction: TextInputAction.done,
                  onChanged: (_) {
                    if (_modelNotice != null) setState(() => _modelNotice = null);
                  },
                  onSubmitted: (_) => save(),
                ),
              if (saved == null || canLoad) ...[
                modelLoadRow(
                  context,
                  loading: loading,
                  reload: models.isNotEmpty,
                  onPressed: busy ? null : load,
                ),
                if (models.isNotEmpty || (saved == null && !manual && model.text.isEmpty))
                  TRNavigationRow(
                    disclosure: false,
                    enabled: !busy,
                    onPressed: busy
                        ? null
                        : () => setState(() {
                            // Do not submit a hidden value when returning from manual entry.
                            if (manual && !models.contains(model.text)) model.clear();
                            manual = !manual;
                            _modelNotice = null;
                          }),
                    label: Text(manual ? l.modelChooseList : l.modelEnterId),
                  ),
              ],
            ],
          ),
          if (_modelNotice case final message?)
            TRAlert(variant: TRStatusVariant.warning, title: Text(message)),
          Section.list(
            key: const ValueKey('provider-advanced'),
            title: l.providerAdvanced,
            children: [
              TRDisclosureRow(
                label: Text(l.providerWindows),
                summary: providerSummary(context, overrides.length, fallback: l.effortAuto),
                content: TRDividedRows(
                  children: [
                    for (final entry in overrides.entries)
                      TRNavigationRow(
                        label: TRText.inherit(
                          entry.key,
                          weight: TRTextWeight.medium,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        description: Text(l.providerWindowCount(numbers.format(entry.value))),
                        enabled: !busy,
                        onPressed: busy ? null : () => editLimit(entry.key),
                      ),
                    TRNavigationRow(
                      key: const ValueKey('provider-add-window'),
                      disclosure: false,
                      leading: const Icon(LucideIcons.plus),
                      label: AppText.support(l.providerAddWindow),
                      enabled: !busy,
                      onPressed: busy ? null : editLimit,
                    ),
                    if (overrides.isNotEmpty) AppText.support(l.providerWindowsHint),
                  ],
                ),
              ),
              TRDisclosureRow(
                label: Text(l.providerEfforts),
                summary: providerSummary(context, efforts.length, fallback: l.effortAuto),
                content: TRDividedRows(
                  children: [
                    for (final entry in efforts.entries)
                      TRNavigationRow(
                        label: TRText.inherit(
                          entry.key,
                          weight: TRTextWeight.medium,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        description: Text(effortLabel(l, entry.value)),
                        enabled: !busy,
                        onPressed: busy ? null : () => editEffort(entry.key),
                      ),
                    TRNavigationRow(
                      key: const ValueKey('provider-add-effort'),
                      disclosure: false,
                      leading: const Icon(LucideIcons.plus),
                      label: AppText.support(l.providerAddEffort),
                      enabled: !busy,
                      onPressed: busy ? null : editEffort,
                    ),
                    if (efforts.isNotEmpty) AppText.support(l.providerEffortsHint),
                  ],
                ),
              ),
              ...providerRequestFields(
                context,
                options: options,
                headers: headers,
                keptSecretCount: replacing || removeCredentials ? 0 : (saved?.headerNames.length ?? 0),
                busy: busy,
                onChanged: () => setState(_credentialsChanged),
              ),
            ],
          ),
          if (widget.canRemove)
            TRButton(
              intent: AppAction.destructive,
              appearance: AppAction.editorRemoval,
              loading: commandRunning(_mutation) && _removing,
              onPressed: busy ? null : remove,
              child: Text(context.l10n.commonRemove),
            ),
          if (error != null) ErrorAlert(error!, key: _errorKey),
        ],
      ),

      busy: busy,
      changed:
          removeCredentials ||
          options.lookupChanged ||
          limitsChanged ||
          effortsChanged ||
          headers.isNotEmpty ||
          preset.id != (saved?.preset ?? 'custom'),
      fields: {
        name: saved?.name ?? '',
        url: saved?.baseUrl ?? preset.baseUrl,
        model: saved?.model ?? '',
        keyField: '',
        options.body: options.initialBody,
        options.header: options.initialHeader,
      },
      primaryAction: TRButton(
        intent: AppAction.commit,
        loading: commandRunning(_mutation) && !_removing,
        onPressed: busy ? null : save,
        child: Text(
          saved == null
              ? l.environmentsAdd
              : TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) ==
                    TRAdaptiveWidthClass.compact
              ? l.commonSave
              : l.settingsSaveChanges,
        ),
      ),
    );
  }
}
