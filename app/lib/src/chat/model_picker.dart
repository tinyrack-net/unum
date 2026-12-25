import '../queries.dart';

import 'dart:async';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';

/// Cannot collide with a model: IDs never contain control characters.
const _manual = '\u0000';

/// The model of one connection: a searchable list whose last item switches to
/// typing an ID. Null [models] are still loading. Spread into a settings form.
List<Widget> modelIdRows(
  BuildContext context, {
  required TextEditingController id,
  required List<String>? models,
  required bool manual,
  required bool enabled,
  required ValueChanged<bool> onManual,
  required VoidCallback onChanged,
  required VoidCallback onSubmitted,
  bool canList = true,
  String? errorText,
}) {
  final l = context.l10n;
  if (manual) {
    return [
      TRTextField(
        key: const ValueKey('model-id'),
        label: l.modelIdentifier,
        controller: id,
        enabled: enabled,
        autofocus: true,
        errorText: errorText,
        textInputAction: TextInputAction.done,
        onChanged: (_) => onChanged(),
        onSubmitted: (_) => onSubmitted(),
        trailingAction: canList
            ? TRFieldAction(
                icon: LucideIcons.list,
                label: l.modelChooseList,
                onPressed: () => onManual(false),
              )
            : null,
      ),
    ];
  }
  if (models == null) return [TRSelect<String>.loading(label: l.modelName, loadingLabel: l.modelLoading)];
  final current = id.text;
  return [
    TRSelect<String>.controlled(
      key: const ValueKey('model-select'),
      presentation: TRSelectPresentation.adaptive(context),
      width: double.infinity,
      label: l.modelName,
      placeholder: l.modelChoose,
      searchable: true,
      searchPlaceholder: l.modelSearch,
      noResultsText: l.modelNoResults,
      enabled: enabled,
      errorText: errorText,
      value: current.isEmpty ? null : current,
      filter: (item, query) =>
          item.value == _manual || item.label.toLowerCase().contains(query.trim().toLowerCase()),
      items: [
        for (final model in {if (current.isNotEmpty) current, ...models})
          TRSelectItem(value: model, label: model),
        TRSelectItem(value: _manual, label: l.modelManual, leading: const Icon(LucideIcons.pencil)),
      ],
      onValueChange: (value) {
        if (value == _manual) {
          onManual(true);
        } else if (value != null && value != current) {
          id.text = value;
          onChanged();
        }
      },
    ),
  ];
}

/// Every provider's models in one searchable list: a popup on wide screens,
/// a bottom sheet on phones.
///
/// [value] is a conversation's model or the default model. When it is null or
/// its provider was removed, the select shows the default model, which is
/// what the server uses in that case.
class ModelSelect extends StatefulWidget {
  const ModelSelect({
    super.key,
    required this.session,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.label,
    this.before = const [],
    this.after = const [],
  });
  final AppSession session;
  final ModelChoice? value;
  final ValueChanged<ModelChoice> onChanged;
  final bool enabled;
  final String? label;

  /// Rows sharing this field's form, so related settings read as one group.
  final List<Widget> before, after;

  @override
  State<ModelSelect> createState() => _ModelSelectState();
}

class _ModelSelectState extends State<ModelSelect> {
  LlmProviders? catalog;
  final models = <String, List<String>>{};
  bool partial = false;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    catalog = widget.session.queries.peek(Queries.providers);
    if (catalog case final data?) {
      loading = false;
      for (final p in data.providers) {
        models[p.id] = widget.session.queries.peek(widget.session.queries.models(p.id)) ?? const [];
      }
    }

    _load(reuseModels: true);
  }

  Future<void> _load({bool reuseModels = false}) async {
    partial = false;
    final queries = widget.session.queries;
    try {
      final data = await widget.session.queries.fetch(Queries.providers);
      if (!mounted) return;
      catalog = data;
      // The sheet takes a snapshot of its rows. Bound discovery so an offline
      // provider cannot hold up all the others; the chosen model stays.
      await Future.wait(
        data.providers.map((p) async {
          try {
            models[p.id] = await queries
                .fetch(
                  queries.models(p.id),
                  staleTime: reuseModels ? const Duration(minutes: 5) : Duration.zero,
                )
                .timeout(const Duration(seconds: 4));
          } on ApiException catch (e) {
            if (e.unauthorized) rethrow;
            partial = true;
          } on TimeoutException {
            partial = true;
          }
        }),
      );
    } on ApiException catch (e) {
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void _reload() {
    setState(() => loading = true);
    _load();
  }

  Future<void> _enter(ModelChoice? selected) async {
    final data = catalog!;
    final onChanged = widget.onChanged;
    // The select returns focus to its trigger when it closes. Open afterwards.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final choice = await showTREditor<ModelChoice>(
      context: context,
      builder: (_) => _ModelIdEditor(providers: data.providers, initial: selected?.provider),
    );
    // Opening the editor may close the panel this field lives in.
    if (choice != null && choice != selected) onChanged(choice);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final label = widget.label ?? l.modelChat;
    final data = catalog;
    Widget form(List<Widget> model) =>
        TRSettingsForm(children: [...widget.before, ...model, ...widget.after]);
    if (loading) {
      return form([TRSelect<ModelChoice>.loading(label: label, loadingLabel: l.demoLoading)]);
    }
    final retry = TRNavigationRow(
      label: Text(l.modelFailed),
      description: Text(l.routerRetry),
      disclosure: false,
      onPressed: widget.enabled ? _reload : null,
    );
    if (data == null) return form([retry]);
    final providers = {for (final p in data.providers) p.id: p};
    final value = widget.value;
    final selected = value != null && providers.containsKey(value.provider) ? value : data.defaultModel;
    final choices = <ModelChoice>{
      for (final p in data.providers)
        for (final id in models[p.id] ?? const <String>[])
          if (id.isNotEmpty) (provider: p.id, model: id),
      ?selected,
    };
    return form([
      TRSelect<ModelChoice>.controlled(
        enabled: widget.enabled,
        label: label,
        width: double.infinity,
        presentation: TRSelectPresentation.adaptive(context),
        searchable: true,
        // Provider lookup still works when a single repeated subtitle is hidden.
        filter: (item, query) {
          final term = query.trim().toLowerCase();
          return item.value.model == _manual ||
              item.label.toLowerCase().contains(term) ||
              (providers[item.value.provider]?.name.toLowerCase().contains(term) ?? false);
        },
        searchPlaceholder: l.modelSearch,
        noResultsText: l.modelNoResults,
        placeholder: l.modelChoose,
        value: selected,
        items: [
          for (final c in choices)
            TRSelectItem(
              value: c,
              label: c.model,
              description: providers.length > 1 ? providers[c.provider]?.name : null,
            ),
          if (providers.isNotEmpty)
            TRSelectItem(
              value: (provider: '', model: _manual),
              label: l.modelManual,
              leading: const Icon(LucideIcons.pencil),
            ),
        ],
        onValueChange: (choice) {
          if (choice == null || !widget.enabled) return;
          if (choice.model == _manual) {
            unawaited(_enter(selected));
          } else if (choice != selected) {
            widget.onChanged(choice);
          }
        },
      ),
      if (partial) retry,
    ]);
  }
}

class _ModelIdEditor extends StatefulWidget {
  const _ModelIdEditor({required this.providers, this.initial});
  final List<LlmProviderView> providers;
  final String? initial;
  @override
  State<_ModelIdEditor> createState() => _ModelIdEditorState();
}

class _ModelIdEditorState extends State<_ModelIdEditor> {
  final model = TextEditingController();
  late final initial = widget.providers.any((p) => p.id == widget.initial)
      ? widget.initial!
      : widget.providers.first.id;
  late String provider = initial;

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }

  void apply() {
    final id = model.text.trim();
    if (id.isEmpty || ModalRoute.isCurrentOf(context) == false) return;
    Navigator.pop<ModelChoice>(context, (provider: provider, model: id));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AppEditor(
      title: Text(l.modelEnterId),
      fields: {model: ''},
      changed: provider != initial,
      content: TRSettingsForm(
        children: [
          if (widget.providers.length > 1)
            TRSelect<String>.controlled(
              presentation: TRSelectPresentation.adaptive(context),
              width: double.infinity,
              inlineValue: true,
              label: l.modelProvider,
              value: provider,
              items: [for (final p in widget.providers) TRSelectItem(value: p.id, label: p.name)],
              onValueChange: (value) {
                if (value != null) setState(() => provider = value);
              },
            ),
          TRTextField(
            key: const ValueKey('model-id'),
            label: l.modelIdentifier,
            controller: model,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => apply(),
          ),
        ],
      ),
      primaryAction: ValueListenableBuilder(
        valueListenable: model,
        builder: (context, value, _) => TRButton(
          intent: AppAction.commit,
          onPressed: value.text.trim().isEmpty ? null : apply,
          child: Text(l.commonApply),
        ),
      ),
    );
  }
}
