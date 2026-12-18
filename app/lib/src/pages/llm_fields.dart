import 'package:agent_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'provider_headers.dart';
import '../loading.dart';

/// State shared by the setup wizard and the settings page.
class LlmFieldsController extends ChangeNotifier {
  LlmFieldsController({required String baseUrl, required String model, required this.serverHasKey})
    : baseUrl = TextEditingController(text: baseUrl),
      model = TextEditingController(text: model);

  final TextEditingController baseUrl;
  final TextEditingController model;
  final TextEditingController apiKey = TextEditingController();

  /// The server already has a key (environment or saved settings).
  final bool serverHasKey;
  LlmPreset? preset;
  final headers = <ProviderHeader>[];
  bool manual = false;
  int _revision = 0;

  PutLlmProvider? get provider {
    final p = preset;
    if (p == null) return null;
    final values = headerValues(headers);
    if (values == null) throw ApiException(400, currentMessages.providerHeaderInvalid);
    return PutLlmProvider(
      name: p.name,
      preset: p.id,
      baseUrl: baseUrl.text.trim(),
      apiKey: apiKeyOrNull,
      model: model.text.trim(),
      headers: values,
    );
  }

  void invalidate() {
    _revision++;
    models = const [];
    error = null;
    notifyListeners();
  }

  void select(LlmPreset? next, LlmDefaults defaults) {
    preset = next;
    apiKey.clear();
    for (final h in headers) {
      h.dispose();
    }
    headers.clear();
    baseUrl.text = next?.baseUrl ?? defaults.baseUrl;
    model.text = next == null ? defaults.model : '';
    manual = next != null;
    invalidate();
  }

  List<String> models = const [];
  String? error;
  bool loading = false;
  bool _disposed = false;

  String? get apiKeyOrNull => apiKey.text.trim().isEmpty ? null : apiKey.text.trim();

  Future<void> loadModels(CoreApi api, {String? setupCode}) async {
    final revision = _revision;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final options = await api.models(
        baseUrl: baseUrl.text.trim(),
        apiKey: apiKeyOrNull,
        setupCode: setupCode,
        provider: provider,
      );
      if (_revision != revision) return;
      models = options.toSet().toList();
      manual = models.isEmpty;
    } on ApiException catch (e) {
      if (_revision != revision) return;
      models = const [];
      manual = true;
      error = e.message;
      rethrow;
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    baseUrl.dispose();
    model.dispose();
    apiKey.dispose();
    for (final h in headers) {
      h.dispose();
    }
    super.dispose();
  }
}

class LlmFields extends StatefulWidget {
  const LlmFields({
    required this.controller,
    required this.api,
    this.setupCode,
    this.enabled = true,
    super.key,
  });

  final bool enabled;

  final LlmFieldsController controller;
  final CoreApi api;
  final String? setupCode;

  @override
  State<LlmFields> createState() => _LlmFieldsState();
}

class _LlmFieldsState extends State<LlmFields> {
  LlmFieldsController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
    // The list is what makes the picker useful; load it right away when the
    // server can answer without a new key.
    if (widget.setupCode == null && c.models.isEmpty && !c.loading && c.serverHasKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  Future<void> _load() async {
    if (!mounted || c.loading || !widget.enabled) return;
    try {
      await c.loadModels(widget.api, setupCode: widget.setupCode);
    } on ApiException {
      // Shown through c.error.
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = c.model.text.trim();
    // The saved model stays selectable even when the provider no longer
    // lists it (or the list could not be loaded).
    final models = [if (current.isNotEmpty && !c.models.contains(current)) current, ...c.models];
    final phone = MediaQuery.sizeOf(context).width < 600;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
      children: [
        TRTextField(
          label: context.l10n.modelUrl,
          enabled: widget.enabled,
          controller: c.baseUrl,
          keyboardType: TextInputType.url,
          onChanged: (_) {
            c.apiKey.clear();
            for (final h in c.headers) {
              h.value.clear();
            }
            c.invalidate();
          },
        ),
        TRTextField(
          label: context.l10n.modelKey,
          controller: c.apiKey,
          obscureText: true,
          enabled: widget.enabled,
          onChanged: (_) => c.invalidate(),
          placeholder: widget.setupCode != null && c.preset == null && c.serverHasKey
              ? context.l10n.modelServerKey
              : context.l10n.modelEnterKey,
        ),
        if (c.preset != null)
          ProviderHeaders(headers: c.headers, busy: !widget.enabled, onChanged: c.invalidate),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: TRSpacing.small,
          children: [
            Expanded(
              child: c.manual
                  ? TRTextField(
                      label: context.l10n.modelIdentifier,
                      controller: c.model,
                      enabled: widget.enabled,
                    )
                  : c.loading && models.isEmpty
                  ? LoadingRegion(child: LoadingField(label: context.l10n.modelName))
                  : TRSelect<String>.controlled(
                      label: context.l10n.modelName,
                      // Fill the row like the text fields above; without a width the
                      // trigger shrinks to the selected name.
                      width: double.infinity,
                      value: current.isEmpty ? null : current,
                      placeholder: context.l10n.modelChoose,
                      enabled: widget.enabled && models.isNotEmpty,
                      searchable: true,
                      searchPlaceholder: context.l10n.modelSearch,
                      noResultsText: context.l10n.modelNoResults,
                      presentation: phone
                          ? const TRSelectPresentation.sheet(maxExtent: 0.85)
                          : const TRSelectPresentation.layer(),
                      items: [for (final m in models) TRSelectItem(value: m, label: m)],
                      onValueChange: (v) {
                        if (v != null) setState(() => c.model.text = v);
                      },
                    ),
            ),
            if (widget.setupCode != null && (!c.manual || c.models.isNotEmpty))
              TRIconButton(
                label: c.manual ? context.l10n.modelChooseList : context.l10n.modelEnterId,
                appearance: TRAppearance.ghost,
                icon: Icon(c.manual ? LucideIcons.list : LucideIcons.pencil),
                onPressed: () => setState(() => c.manual = !c.manual),
              ),
            TRIconButton(
              appearance: TRAppearance.outline,
              label: c.models.isEmpty ? context.l10n.modelLoad : context.l10n.modelReload,
              loading: c.loading,
              icon: const Icon(LucideIcons.refreshCw),
              onPressed: !widget.enabled || c.loading ? null : _load,
            ),
          ],
        ),
        if (c.error != null)
          TRAlert(
            variant: TRStatusVariant.warning,
            title: Text(context.l10n.modelFailed),
            description: Text(c.error!),
          ),
      ],
    );
  }
}
