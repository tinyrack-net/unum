import 'package:flutter/foundation.dart' show mapEquals;
import 'package:intl/intl.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart';
import '../loading.dart';
import 'provider_headers.dart';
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

class _ProviderDialogState extends State<ProviderDialog> {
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
  late final name = TextEditingController(text: saved?.name);
  late final url = TextEditingController(text: saved?.baseUrl ?? preset.baseUrl);
  late final model = TextEditingController(text: saved?.model);
  final keyField = TextEditingController();
  final headers = <ProviderHeader>[];
  late final overrides = <String, int>{...?saved?.modelOverrides};
  bool get limitsChanged => !mapEquals(overrides, saved?.modelOverrides ?? const <String, int>{});
  bool busy = false, loading = false;
  String? error;
  List<String> models = [];
  bool get hasKey => saved != null && saved!.keySource != 'none';
  bool get hasSecrets => hasKey || (saved?.headerNames.isNotEmpty ?? false);
  bool get replacing => keyField.text.trim().isNotEmpty || headers.isNotEmpty;
  bool get urlChanged => saved != null && url.text.trim() != saved!.baseUrl;

  @override
  void dispose() {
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
      preset = next;
      url.text = preset.baseUrl;
      model.clear();
      overrides.clear();
      keyField.clear();
      for (final h in headers) {
        h.dispose();
      }
      headers.clear();
      error = null;
    });
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final result = await widget.session.queries.fetch(widget.session.queries.models(saved!.id));
      if (!mounted) return;
      setState(() {
        models = result.toSet().toList();
        if (models.isEmpty) error = context.l10n.providerNoModels;
      });
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = context.l10n.providerListFailed);
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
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

  bool get canLoad => saved != null && !replacing && !urlChanged;

  Future<List<String>> discover() async {
    final queries = widget.session.queries;
    try {
      return await queries.fetch(queries.models(saved!.id), staleTime: const Duration(minutes: 5));
    } on ApiException catch (e) {
      if (e.unauthorized && mounted) await widget.session.unauthorized();
      rethrow;
    }
  }

  Future<void> remove() async {
    final provider = saved!;
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.mcpRemovePrompt(provider.name),
      action: context.l10n.commonRemove,
      description: context.l10n.providerRemoveHint,
    );
    if (mounted && ok) await submit(() => widget.session.api.deleteProvider(provider.id));
  }

  Future<void> save() async {
    if (busy) return;
    if ([name, url, model].any((c) => c.text.trim().isEmpty)) {
      setState(() => error = context.l10n.providerRequired);
      return;
    }
    final key = keyField.text.trim();
    final keep = hasSecrets && !replacing;
    // Vault replaces the key and headers as a set, never individually.
    if ((keep && urlChanged) || (hasKey && headers.isNotEmpty && key.isEmpty)) {
      setState(() => error = context.l10n.providerCredentialsRequired);
      return;
    }
    final values = headerValues(headers);
    if (values == null) {
      setState(() => error = context.l10n.providerHeaderInvalid);
      return;
    }
    final input = PutLlmProvider(
      name: name.text.trim(),
      preset: preset.id,
      baseUrl: url.text.trim(),
      model: model.text.trim(),
      keepCredentials: keep,
      apiKey: key.isEmpty ? null : key,
      headers: values,
      modelOverrides: limitsChanged ? overrides : null,
    );
    await submit(() => widget.session.api.saveProvider(input, id: saved?.id));
  }

  Future<void> submit(Future<LlmProviders> Function() action) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await action();
      if (mounted) Navigator.pop(context, result);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = e.message);
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    return AppEditor(
      title: Text(saved == null ? context.l10n.providerAdd : context.l10n.providerEdit),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRSettingsForm(
            children: [
              if (saved == null)
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  label: context.l10n.providerPreset,
                  width: double.infinity,
                  value: preset.id,
                  enabled: !busy,
                  items: [
                    for (final p in presets)
                      TRSelectItem(
                        value: p.id,
                        label: p.id == 'custom' ? context.l10n.settingsOpenAICompatibleProvider : p.name,
                      ),
                  ],
                  onValueChange: changePreset,
                ),
              if (preset.id == 'opencode-go')
                TRText(
                  context.l10n.providerSessionHeader,
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                ),
              TRTextField(
                label: context.l10n.providerName,
                controller: name,
                textInputAction: TextInputAction.next,
                enabled: !busy,
              ),
            ],
          ),
          TRSettingsForm(
            children: [
              TRTextField(
                label: context.l10n.modelUrl,
                controller: url,
                enabled: !busy,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                onChanged: (_) => setState(() {
                  error = null;
                  models = [];
                  keyField.clear();
                  for (final h in headers) {
                    h.value.clear();
                  }
                }),
              ),
              TRTextField(
                label: context.l10n.modelKey,
                controller: keyField,
                onChanged: (_) => setState(() => error = null),
                textInputAction: TextInputAction.next,
                enabled: !busy,
                obscureText: true,
                maxLines: 1,
                placeholder: switch (preset.id) {
                  'anthropic' => context.l10n.providerAnthropicKey,
                  'gemini' => context.l10n.providerGoogleKey,
                  _ => context.l10n.providerBearer,
                },
              ),
              if (hasKey)
                TRText(context.l10n.providerKeeping, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
              if (hasSecrets && (saved!.headerNames.isNotEmpty || headers.isNotEmpty))
                TRText(
                  context.l10n.providerSecretsWarning(
                    [if (hasKey) context.l10n.modelKey, ...saved!.headerNames].join(', '),
                  ),
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                ),
            ],
          ),
          TRSettingsForm(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: TRSpacing.small,
                children: [
                  Expanded(
                    child: TRTextField(
                      label: context.l10n.modelIdentifier,
                      enabled: !busy,
                      controller: model,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => save(),
                    ),
                  ),
                  if (canLoad)
                    TRIconButton(
                      label: context.l10n.providerListSaved,
                      icon: const Icon(LucideIcons.refreshCw),
                      loading: loading,
                      onPressed: busy || loading ? null : load,
                    ),
                ],
              ),
              if (canLoad && loading && models.isEmpty)
                LoadingRegion(child: LoadingField(label: context.l10n.modelAvailable))
              else if (canLoad && models.isNotEmpty)
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  width: double.infinity,
                  label: context.l10n.modelAvailable,
                  searchable: true,
                  enabled: !busy,
                  value: models.contains(model.text) ? model.text : null,
                  items: [for (final id in models) TRSelectItem(value: id, label: id)],
                  onValueChange: (v) {
                    if (v != null) setState(() => model.text = v);
                  },
                ),
            ],
          ),
          TRCollapsible(
            key: const ValueKey('provider-advanced'),
            trigger: Text(l.providerAdvanced),
            content: TRDividedRows(
              children: [
                TRText(l.providerWindows),
                for (final entry in overrides.entries)
                  TRNavigationRow(
                    label: Text(entry.key, maxLines: 2, overflow: TextOverflow.ellipsis),
                    description: Text(l.providerWindowCount(numbers.format(entry.value))),
                    onPressed: () => editLimit(entry.key),
                  ),
                TRNavigationRow(
                  key: const ValueKey('provider-add-window'),
                  leading: const Icon(LucideIcons.plus),
                  label: Text(l.providerAddWindow),
                  onPressed: editLimit,
                ),
                TRText(l.providerWindowsHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                ProviderHeaders(headers: headers, busy: busy, onChanged: () => setState(() => error = null)),
              ],
            ),
          ),
          if (widget.canRemove)
            TRButton(
              intent: TRIntent.danger,
              appearance: TRAppearance.outline,
              onPressed: busy ? null : remove,
              child: Text(context.l10n.commonRemove),
            ),
          if (error != null) ErrorAlert(error!),
        ],
      ),

      busy: busy,
      changed: limitsChanged || headers.isNotEmpty || preset.id != (saved?.preset ?? 'custom'),
      fields: {
        name: saved?.name ?? '',
        url: saved?.baseUrl ?? preset.baseUrl,
        model: saved?.model ?? '',
        keyField: '',
      },
      primaryAction: TRButton(
        intent: TRIntent.primary,
        loading: busy,
        onPressed: busy ? null : save,
        child: Text(saved == null ? context.l10n.environmentsAdd : context.l10n.settingsSaveChanges),
      ),
    );
  }
}
