import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';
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
  late LlmPreset preset = widget.presets.firstWhere((p) => p.id == (saved?.preset ?? 'custom'));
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
      final next = widget.presets.firstWhere((p) => p.id == id);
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
      final result = await widget.session.api.providerModels(saved!.id);
      if (!mounted) return;
      setState(() {
        models = result.toSet().toList();
        if (models.isEmpty) error = 'No models listed. Enter a model ID instead.';
      });
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = 'Could not list models. Enter a model ID instead.');
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> save() async {
    if (busy) return;
    if ([name, url, model].any((c) => c.text.trim().isEmpty)) {
      setState(() => error = 'Enter a name, API base URL and model ID.');
      return;
    }
    final values = keep ? <String, String>{} : headerValues(headers);
    if (values == null) {
      setState(() => error = 'Each header needs a unique name and a value.');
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
    return TRDialog(
      title: Text(saved == null ? 'Add provider' : 'Edit provider'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          if (saved == null)
            TRSelect<String>.controlled(
              label: 'Preset',
              width: double.infinity,
              value: preset.id,
              enabled: !busy,
              items: [for (final p in widget.presets) TRSelectItem(value: p.id, label: p.name)],
              onValueChange: changePreset,
            ),
          if (preset.id == 'opencode-go')
            const TRText(
              'Use a Chat Completions model. AGENT supplies the session header.',
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          TRTextField(label: 'Connection name', controller: name, enabled: !busy),
          if (hasSecrets)
            Row(
              spacing: TRSpacing.small,
              children: [
                Expanded(child: TRText('Replace saved credentials', weight: TRTextWeight.medium)),
                TRSwitch(
                  semanticLabel: 'Replace saved credentials',
                  checked: replacing,
                  onCheckedChange: (v) {
                    if (busy) return;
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
              ],
            ),
          if (hasSecrets)
            TRText(
              keep
                  ? 'Keeping ${[if (saved!.keySource != 'none') 'API key', ...saved!.headerNames].join(', ')}. Replace credentials to change the URL.'
                  : 'Saving replaces all secrets. Blank fields remove the saved key and headers.',
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          TRTextField(
            label: 'API base URL',
            controller: url,
            enabled: !busy && !keep,
            keyboardType: TextInputType.url,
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
              label: 'API key',
              controller: keyField,
              enabled: !busy,
              obscureText: true,
              maxLines: 1,
              placeholder: switch (preset.id) {
                'anthropic' => 'Anthropic API key',
                'gemini' => 'Google API key',
                _ => 'Optional bearer token',
              },
            ),
            ProviderHeaders(headers: headers, busy: busy),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: TRSpacing.small,
            children: [
              Expanded(
                child: TRTextField(label: 'Model ID', enabled: !busy, controller: model),
              ),
              if (canLoad)
                TRIconButton(
                  label: 'List saved provider models',
                  icon: const Icon(LucideIcons.refreshCw),
                  loading: loading,
                  onPressed: busy || loading ? null : load,
                ),
            ],
          ),
          if (canLoad && models.isNotEmpty)
            TRSelect<String>.controlled(
              width: double.infinity,
              label: 'Available models',
              searchable: true,
              enabled: !busy,
              value: models.contains(model.text) ? model.text : null,
              items: [for (final id in models) TRSelectItem(value: id, label: id)],
              onValueChange: (v) {
                if (v != null) setState(() => model.text = v);
              },
            ),
          if (error != null) ErrorAlert(error!),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.primary,
            loading: busy,
            onPressed: busy ? null : save,
            child: Text(saved == null ? 'Add' : 'Save changes'),
          ),
        ],
      ),
    );
  }
}
