import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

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

  List<String> models = const [];
  String? error;
  bool loading = false;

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
      notifyListeners();
    }
  }

  @override
  void dispose() {
    baseUrl.dispose();
    model.dispose();
    apiKey.dispose();
    super.dispose();
  }
}

class LlmFields extends StatefulWidget {
  const LlmFields({required this.controller, required this.api, this.setupCode, super.key});

  final LlmFieldsController controller;
  final CoreApi api;
  final String? setupCode;

  @override
  State<LlmFields> createState() => _LlmFieldsState();
}

class _LlmFieldsState extends State<LlmFields> {
  String _filter = '';

  LlmFieldsController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  Future<void> _load() async {
    try {
      await c.loadModels(widget.api, setupCode: widget.setupCode);
    } on ApiException {
      // Shown through c.error.
    }
  }

  @override
  Widget build(BuildContext context) {
    final filtered = c.models.where((m) => m.toLowerCase().contains(_filter.toLowerCase())).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14,
      children: [
        TRTextField(label: 'API base URL', controller: c.baseUrl, keyboardType: TextInputType.url),
        TRTextField(
          label: 'API key',
          controller: c.apiKey,
          obscureText: true,
          placeholder: c.serverHasKey ? 'Leave empty to use the key configured on the server' : 'sk-…',
          helperText: c.serverHasKey ? 'The server already has a key.' : null,
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: 8,
          children: [
            Expanded(
              child: TRTextField(
                label: 'Model',
                controller: c.model,
                placeholder: 'provider/model',
                onChanged: (v) => setState(() => _filter = v),
              ),
            ),
            TRButton(
              appearance: TRAppearance.outline,
              loading: c.loading,
              onPressed: c.loading ? null : _load,
              child: Text(c.models.isEmpty ? 'Load models' : 'Reload'),
            ),
          ],
        ),
        if (c.error != null)
          TRAlert(
            variant: TRStatusVariant.warning,
            title: const Text('Could not load models'),
            description: Text(c.error!),
          ),
        if (c.models.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: TRCard(
              variant: TRCardVariant.outlined,
              padding: TRCardPadding.none,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: filtered.length,
                itemBuilder: (context, i) {
                  final m = filtered[i];
                  final selected = m == c.model.text;
                  return ListTile(
                    dense: true,
                    selected: selected,
                    title: Text(m),
                    trailing: selected ? const Icon(Icons.check, size: 18) : null,
                    onTap: () => setState(() {
                      c.model.text = m;
                      _filter = '';
                    }),
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}
