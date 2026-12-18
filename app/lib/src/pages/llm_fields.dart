import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

/// State shared by the setup wizard and the settings page.
class LlmFieldsController extends ChangeNotifier {
  LlmFieldsController({required String baseUrl, required String model, required this.serverHasKey})
    : baseUrl = TextEditingController(text: baseUrl),
      model = TextEditingController(text: model);

  final TextEditingController baseUrl;
  final TextEditingController window = TextEditingController();
  final TextEditingController model;
  final TextEditingController apiKey = TextEditingController();

  /// The server already has a key (environment or saved settings).
  final bool serverHasKey;

  List<String> models = const [];
  String? error;
  bool loading = false;
  bool _disposed = false;

  String? get apiKeyOrNull => apiKey.text.trim().isEmpty ? null : apiKey.text.trim();

  Future<void> loadModels(CoreApi api, {String? setupCode}) async {
    loading = true;
    error = null;
    notifyListeners();
    try {
      models = await api.models(baseUrl: baseUrl.text.trim(), apiKey: apiKeyOrNull, setupCode: setupCode);
    } on ApiException catch (e) {
      models = const [];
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
    window.dispose();
    model.dispose();
    apiKey.dispose();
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
          label: 'API base URL',
          enabled: widget.enabled,
          controller: c.baseUrl,
          keyboardType: TextInputType.url,
        ),
        TRTextField(
          label: 'API key',
          controller: c.apiKey,
          obscureText: true,
          enabled: widget.enabled,
          placeholder: widget.setupCode != null && c.serverHasKey
              ? 'Leave blank to use the server key'
              : 'Enter API key',
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: TRSpacing.small,
          children: [
            Expanded(
              child: TRSelect<String>.controlled(
                label: 'Model',
                // Fill the row like the text fields above; without a width the
                // trigger shrinks to the selected name.
                width: double.infinity,
                value: current.isEmpty ? null : current,
                placeholder: c.loading ? 'Loading models…' : 'Choose a model',
                enabled: widget.enabled && models.isNotEmpty,
                searchable: true,
                searchPlaceholder: 'Search models',
                noResultsText: 'No model matches',
                presentation: phone
                    ? const TRSelectPresentation.sheet(maxExtent: 0.85)
                    : const TRSelectPresentation.layer(),
                items: [for (final m in models) TRSelectItem(value: m, label: m)],
                onValueChange: (v) {
                  if (v != null && v != current) {
                    setState(() {
                      c.window.clear();
                      c.model.text = v;
                    });
                  }
                },
              ),
            ),
            TRIconButton(
              appearance: TRAppearance.outline,
              label: c.models.isEmpty ? 'Load models' : 'Reload models',
              loading: c.loading,
              icon: const Icon(LucideIcons.refreshCw),
              onPressed: !widget.enabled || c.loading ? null : _load,
            ),
          ],
        ),
        if (widget.setupCode == null)
          TRTextField(
            label: 'Context window (tokens)',
            placeholder: 'Automatic',
            enabled: widget.enabled,
            controller: c.window,
            keyboardType: TextInputType.number,
          ),
        if (c.error != null)
          TRAlert(
            variant: TRStatusVariant.warning,
            title: const Text('Could not load models'),
            description: Text(c.error!),
          ),
      ],
    );
  }
}
