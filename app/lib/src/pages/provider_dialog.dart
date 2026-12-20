import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../session.dart';
import '../widgets.dart';
import '../loading.dart';
import 'provider_headers.dart';

class ProviderDialog extends StatefulWidget {
  const ProviderDialog({required this.session, required this.presets, this.provider, super.key});
  final AppSession session;
  final List<LlmPreset> presets;
  final LlmProviderView? provider;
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
  bool busy = false, replacing = false, loading = false;
  String? error;
  List<String> models = [];
  bool get hasSecrets => saved != null && (saved!.keySource != 'none' || saved!.headerNames.isNotEmpty);
  bool get keep => hasSecrets && !replacing;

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

  Future<void> save() async {
    if (busy) return;
    if ([name, url, model].any((c) => c.text.trim().isEmpty)) {
      setState(() => error = context.l10n.providerRequired);
      return;
    }
    final values = keep ? <String, String>{} : headerValues(headers);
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
      apiKey: keep || keyField.text.trim().isEmpty ? null : keyField.text.trim(),
      headers: values,
    );
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.session.api.saveProvider(input, id: saved?.id);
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
    final canLoad = saved != null && !replacing && url.text.trim() == saved!.baseUrl;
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
              if (hasSecrets)
                TRNavigationRow.toggle(
                  label: Text(context.l10n.providerReplace),
                  description: Text(
                    keep
                        ? context.l10n.providerKeeping(
                            ([
                              if (saved!.keySource != 'none') context.l10n.modelKey,
                              ...saved!.headerNames,
                            ].join(', ')).toString(),
                          )
                        : context.l10n.providerSecretsWarning,
                  ),
                  checked: replacing,
                  onChanged: busy
                      ? null
                      : (v) {
                          setState(() {
                            keyField.clear();
                            for (final h in headers) {
                              h.dispose();
                            }
                            headers.clear();
                            replacing = v;
                            url.text = saved!.baseUrl;
                            models = [];
                          });
                        },
                ),
              TRTextField(
                label: context.l10n.modelUrl,
                controller: url,
                enabled: !busy && !keep,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                onChanged: (_) => setState(() {
                  models = [];
                  keyField.clear();
                  for (final h in headers) {
                    h.value.clear();
                  }
                }),
              ),
              if (!keep) ...[
                TRTextField(
                  label: context.l10n.modelKey,
                  controller: keyField,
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
                ProviderHeaders(headers: headers, busy: busy, onChanged: () => setState(() {})),
              ],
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
          if (error != null) ErrorAlert(error!),
        ],
      ),

      busy: busy,
      changed: replacing || headers.isNotEmpty || preset.id != (saved?.preset ?? 'custom'),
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
