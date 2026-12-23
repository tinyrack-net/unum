import '../queries.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';

/// A model of one provider, shown and sent by its raw ID.
typedef ModelChoice = ({String provider, String model});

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
        models[p.id] = widget.session.queries.peek(widget.session.queries.models(p.id)) ?? [p.model];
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
      // provider cannot hold up all the others; its configured model stays.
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
    final fallback = providers[data.defaultId];
    final value = widget.value;
    final selected = value != null && providers.containsKey(value.provider)
        ? value
        : fallback == null
        ? null
        : (provider: fallback.id, model: fallback.model);
    final choices = <ModelChoice>{
      for (final p in data.providers)
        for (final id in [p.model, ...?models[p.id]])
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
          final term = query.toLowerCase();
          return item.label.toLowerCase().contains(term) ||
              providers[item.value.provider]!.name.toLowerCase().contains(term);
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
              description: providers.length > 1 ? providers[c.provider]!.name : null,
            ),
        ],
        onValueChange: (choice) {
          if (choice != null && choice != selected && widget.enabled) widget.onChanged(choice);
        },
      ),
      if (partial) retry,
    ]);
  }
}
