import '../action_roles.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'provider_headers.dart';
import 'provider_options.dart';
import '../text_roles.dart';

enum ModelLookupIssue { empty, failed }

/// Draft provider for first-run setup and model discovery.
class LlmFieldsController extends ChangeNotifier {
  LlmFieldsController({required String baseUrl, required String model, required this.serverHasKey})
    : _serverUrl = baseUrl,
      baseUrl = TextEditingController(text: baseUrl),
      model = TextEditingController(text: model);

  final TextEditingController baseUrl;
  final TextEditingController model;
  final TextEditingController apiKey = TextEditingController();

  /// The server already has a key in its environment.
  final bool serverHasKey;
  LlmPreset? preset;
  ProviderOptions options = ProviderOptions(null);
  final headers = <ProviderHeader>[];
  bool manual = true;
  int _revision = 0;

  bool get useServerKey =>
      preset == null && serverHasKey && apiKeyOrNull == null && baseUrl.text.trim() == _serverUrl;
  final String _serverUrl;
  PutLlmProvider get provider {
    final p = preset;
    return options.input(
      name: p?.name ?? 'Server',
      preset: p?.id ?? 'bifrost',
      baseUrl: baseUrl.text.trim(),
      apiKey: apiKeyOrNull,
      model: model.text.trim(),
      headers: headers,
    );
  }

  void invalidate() {
    _revision++;
    manual = true;
    models = const [];
    error = null;
    notifyListeners();
  }

  void select(LlmPreset? next, LlmDefaults defaults) {
    preset = next;
    options.dispose();
    options = ProviderOptions(next);
    apiKey.clear();
    for (final h in headers) {
      h.dispose();
    }
    headers.clear();
    baseUrl.text = next?.baseUrl ?? defaults.baseUrl;
    model.text = next == null ? defaults.model : '';
    invalidate();
  }

  List<String> models = const [];
  ModelLookupIssue? error;
  bool loading = false;
  bool _disposed = false;

  String? get apiKeyOrNull => apiKey.text.trim().isEmpty ? null : apiKey.text.trim();

  Future<void> loadModels(CoreApi api, {required String setupCode}) async {
    if (loading || _disposed) return;
    final revision = _revision;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final options = await api.models(useServerKey: useServerKey, setupCode: setupCode, provider: provider);
      if (_revision != revision) return;
      models = options.toSet().toList();
      manual = models.isEmpty;
      if (models.isEmpty) error = ModelLookupIssue.empty;
    } on ApiException {
      if (_revision != revision) return;
      models = const [];
      manual = true;
      error = ModelLookupIssue.failed;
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
    options.dispose();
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
    required this.setupCode,
    required this.onChanged,
    super.key,
  });

  final LlmFieldsController controller;
  final CoreApi api;
  final String setupCode;
  final VoidCallback onChanged;

  @override
  State<LlmFields> createState() => _LlmFieldsState();
}

class _LlmFieldsState extends State<LlmFields> {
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

  void _destinationChanged() {
    c.apiKey.clear();
    for (final h in c.headers) {
      h.value.clear();
    }
    _invalidate();
  }

  void _invalidate() {
    c.invalidate();
    widget.onChanged();
  }

  Future<void> _load() async {
    if (!mounted || c.loading) return;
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
    return TRFlowColumn.fields(
      mainAxisSize: MainAxisSize.max,
      children: [
        TRCollapsible(
          key: ValueKey(c.preset?.id),
          defaultOpen: c.baseUrl.text.isEmpty || c.preset?.id == 'custom',
          trigger: Text(c.preset == null ? context.l10n.modelUrl : context.l10n.setupAdvanced),
          content: TRFlowColumn.group(
            mainAxisSize: MainAxisSize.max,
            children: [
              TRTextField(
                label: context.l10n.modelUrl,
                controller: c.baseUrl,
                keyboardType: TextInputType.url,
                onChanged: (_) => _destinationChanged(),
              ),
              if (c.preset != null) ...[
                ProviderConnection(
                  options: c.options,
                  busy: false,
                  onChanged: _invalidate,
                  onAuthChanged: _destinationChanged,
                ),
                ProviderRequestFields(
                  options: c.options,
                  headers: c.headers,
                  busy: false,
                  onChanged: _invalidate,
                ),
              ],
            ],
          ),
        ),
        if (c.options.auth != 'none')
          TRTextField(
            label: context.l10n.modelKey,
            controller: c.apiKey,
            obscureText: true,
            onChanged: (_) => _invalidate(),
            placeholder: c.useServerKey ? context.l10n.modelServerKey : null,
          ),

        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: TRLayoutGap.inline,
          children: [
            Expanded(
              child: c.manual
                  ? TRTextField(
                      label: context.l10n.modelIdentifier,
                      controller: c.model,
                      onChanged: (_) {
                        if (c.error != null) setState(() => c.error = null);
                        widget.onChanged();
                      },
                    )
                  : TRSelect<String>.controlled(
                      label: context.l10n.modelName,
                      // Fill the row like the text fields above; without a width the
                      // trigger shrinks to the selected name.
                      width: double.infinity,
                      value: current.isEmpty ? null : current,
                      placeholder: context.l10n.modelChoose,
                      enabled: models.isNotEmpty,
                      searchable: true,
                      searchPlaceholder: context.l10n.modelSearch,
                      noResultsText: context.l10n.modelNoResults,
                      presentation: TRSelectPresentation.adaptive(context),
                      items: [for (final m in models) TRSelectItem(value: m, label: m)],
                      onValueChange: (v) {
                        if (v != null) {
                          setState(() => c.model.text = v);
                          widget.onChanged();
                        }
                      },
                    ),
            ),
            if (!c.manual || c.models.isNotEmpty)
              TRIconButton(
                label: c.manual ? context.l10n.modelChooseList : context.l10n.modelEnterId,
                appearance: AppAction.auxiliary,
                icon: Icon(c.manual ? LucideIcons.list : LucideIcons.pencil),
                onPressed: () => setState(() => c.manual = !c.manual),
              ),
            TRIconButton(
              appearance: AppAction.alternative,
              label: c.models.isEmpty ? context.l10n.modelLoad : context.l10n.modelReload,
              loading: c.loading,
              icon: const Icon(LucideIcons.refreshCw),
              onPressed: c.loading ? null : _load,
            ),
          ],
        ),
        if (c.error == null && c.manual) AppText.support(context.l10n.setupModelHint),
        if (c.error case final issue?)
          TRAlert(
            variant: TRStatusVariant.warning,
            title: Text(
              issue == ModelLookupIssue.empty ? context.l10n.providerNoModels : context.l10n.errorModelList,
            ),
          ),
      ],
    );
  }
}
