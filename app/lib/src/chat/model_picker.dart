import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

/// A choice is local until the next message is accepted by core.
class ChatModelPicker extends StatefulWidget {
  const ChatModelPicker({super.key, required this.session, required this.selection});
  final AppSession session;
  final ModelSelection selection;

  @override
  State<ChatModelPicker> createState() => _ChatModelPickerState();
}

class _ChatModelPickerState extends State<ChatModelPicker> {
  static const follow = 'default';
  LlmProviders? catalog;
  String? failure;
  String? warning;
  String provider = follow;
  final model = TextEditingController();
  final window = TextEditingController();
  List<String> models = [];
  bool loading = false;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    model.addListener(() {
      window.text = provider == widget.selection.provider && model.text == widget.selection.model
          ? widget.selection.contextWindow?.toString() ?? ''
          : '';
    });
    _load();
  }

  @override
  void dispose() {
    window.dispose();
    model.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final data = await widget.session.api.providers();
      if (!mounted) return;
      final selected = widget.selection;
      final match = data.providers.where((p) => p.id == selected.provider).firstOrNull;
      setState(() {
        catalog = data;
        if (selected.provider != null && match == null) {
          warning = 'The saved provider was removed. Choose a new connection or confirm the server default.';
        }
      });
      if (match != null) _select(match.id, selected.model);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => failure = e.message);
      }
    }
  }

  Future<void> _select(String id, [String? current]) async {
    final request = ++generation;
    final p = catalog!.providers.where((p) => p.id == id).firstOrNull;
    setState(() {
      provider = id;
      warning = null;
      model.text = current ?? p?.model ?? '';
      models = [];
      loading = p != null;
    });
    if (p == null) return;
    try {
      final options = await widget.session.api.providerModels(id);
      if (mounted && request == generation) setState(() => models = options.toSet().toList());
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted && request == generation) {
        setState(() => warning = 'Could not list models. You can still enter a model ID.');
      }
    } finally {
      if (mounted && request == generation) setState(() => loading = false);
    }
  }

  void _apply() {
    if (provider != follow && model.text.trim().isEmpty) {
      setState(() => warning = 'Enter a model ID.');
      return;
    }
    final value = window.text.trim();
    final n = int.tryParse(value);
    if (provider != follow && value.isNotEmpty && (n == null || n < 1024 || n > 100000000)) {
      setState(() => warning = 'Enter a context window between 1024 and 100000000 tokens.');
      return;
    }
    Navigator.pop(
      context,
      provider == follow
          ? const ModelSelection.server()
          : ModelSelection.pinned(provider, model.text.trim(), contextWindow: n),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = catalog;
    final active = data?.providers.firstWhere((p) => p.id == data.defaultId);
    return TRDialog(
      title: const Text('Chat model'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          if (failure != null)
            ErrorAlert(failure!)
          else if (data == null)
            const Center(child: TRSpinner())
          else ...[
            TRSelect<String>.controlled(
              label: 'Provider',
              width: double.infinity,
              value: provider,
              items: [
                const TRSelectItem(value: follow, label: 'Server default'),
                for (final p in data.providers)
                  TRSelectItem(value: p.id, label: p.name, description: p.model),
              ],
              onValueChange: (id) {
                if (id != null && id != provider) _select(id);
              },
            ),
            if (provider == follow)
              TRText(
                'Currently ${active!.name} · ${active.model}. This chat follows changes to the server default.',
                color: TRTextColor.muted,
              )
            else ...[
              if (loading) const TRText('Loading models…', color: TRTextColor.muted),
              if (models.isNotEmpty)
                ValueListenableBuilder(
                  valueListenable: model,
                  builder: (context, value, _) => TRSelect<String>.controlled(
                    label: 'Available models',
                    width: double.infinity,
                    value: models.contains(value.text) ? value.text : null,
                    placeholder: 'Choose a model',
                    searchable: true,
                    items: [for (final m in models) TRSelectItem(value: m, label: m)],
                    onValueChange: (v) {
                      if (v != null) model.text = v;
                    },
                  ),
                ),
              TRTextField(label: 'Model ID', controller: model),
              TRTextField(
                label: 'Context window (tokens)',
                placeholder: 'Automatic',
                controller: window,
                keyboardType: TextInputType.number,
                helperText: 'Saved for this chat when you send your next message.',
              ),
            ],
            if (warning != null) TRAlert(variant: TRStatusVariant.warning, title: Text(warning!)),
          ],
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: data == null ? null : _apply,
            child: const Text('Apply'),
          ),
        ],
      ),
    );
  }
}
