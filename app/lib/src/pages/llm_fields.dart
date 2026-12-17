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
    final current = c.model.text;
    final filtered = c.models.where((m) => m.toLowerCase().contains(_filter.toLowerCase())).toList()
      // The selected model first, so it is visible without scrolling.
      ..sort((a, b) => (b == current ? 1 : 0) - (a == current ? 1 : 0));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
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
          spacing: TRSpacing.small,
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
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.small,
            children: [
              TRText(
                _filter.isEmpty
                    ? '${c.models.length} models available. Type to filter.'
                    : '${filtered.length} of ${c.models.length} models match.',
                variant: TRTextVariant.caption,
                color: TRTextColor.muted,
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 240),
                child: TRCard(
                  variant: TRCardVariant.outlined,
                  padding: TRCardPadding.none,
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(TRSpacing.extraSmall),
                    itemCount: filtered.length,
                    itemBuilder: (context, i) {
                      final m = filtered[i];
                      return _ModelRow(
                        name: m,
                        selected: m == current,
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
          ),
      ],
    );
  }
}

/// One selectable model in the list. A navigation row draws a disclosure
/// chevron, which reads as "go somewhere"; this is a choice, so it shows a
/// check on the selected row instead.
class _ModelRow extends StatefulWidget {
  const _ModelRow({required this.name, required this.selected, required this.onTap});

  final String name;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ModelRow> createState() => _ModelRowState();
}

class _ModelRowState extends State<_ModelRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.name,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: TRSpacing.medium, vertical: TRSpacing.small),
            decoration: BoxDecoration(
              color: widget.selected
                  ? colors.surfaceSelected
                  : _hover
                  ? colors.surfaceHover
                  : null,
              borderRadius: const BorderRadius.all(TRRadii.medium),
            ),
            child: Row(
              spacing: TRSpacing.small,
              children: [
                Expanded(
                  child: TRText(
                    widget.name,
                    variant: TRTextVariant.bodySm,
                    color: widget.selected ? TRTextColor.defaultColor : TRTextColor.muted,
                    weight: widget.selected ? TRTextWeight.medium : null,
                    truncate: true,
                  ),
                ),
                if (widget.selected) Icon(LucideIcons.check, size: 16, color: colors.primaryForeground),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
