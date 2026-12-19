import '../queries.dart';

import 'dart:async';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../session.dart';
import '../widgets.dart' show secondaryActionSize;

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
    this.compact = false,
    this.label,
  });
  final AppSession session;
  final ModelChoice? value;
  final ValueChanged<ModelChoice> onChanged;
  final bool enabled;

  /// The composer's toolbar button instead of a form field.
  final bool compact;
  final String? label;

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

    _load();
  }

  Future<void> _load() async {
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
            models[p.id] = await queries.fetch(queries.models(p.id)).timeout(const Duration(seconds: 4));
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
    if (loading) {
      final size = widget.compact ? secondaryActionSize(context) : null;
      return LoadingRegion(
        child: widget.compact
            ? LoadingSlot(TRButton(uiSize: size, onPressed: null, child: Text(label)))
            : LoadingField(label: label),
      );
    }
    if (data == null) {
      return TRButton(
        appearance: widget.compact ? TRAppearance.ghost : TRAppearance.outline,
        uiSize: widget.compact ? secondaryActionSize(context) : null,
        onPressed: _reload,
        child: Text('${l.modelFailed} · ${l.routerRetry}'),
      );
    }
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
    final phone = MediaQuery.sizeOf(context).width < 600;
    final select = TRSelect<ModelChoice>.controlled(
      enabled: widget.enabled,
      label: widget.compact ? null : label,
      width: widget.compact ? null : double.infinity,
      appearance: widget.compact ? TRFieldAppearance.ghost : TRFieldAppearance.solid,
      uiSize: widget.compact ? secondaryActionSize(context) : null,
      leading: widget.compact ? const Icon(LucideIcons.cpu) : null,
      presentation: phone
          ? const TRSelectPresentation.sheet(maxExtent: .85)
          : widget.compact
          ? const TRSelectPresentation.layer(
              placement: TRLayerPlacement.topStart,
              width: TRLayerWidth.fixed(400),
            )
          : const TRSelectPresentation.layer(),
      searchable: true,
      searchPlaceholder: l.modelSearch,
      noResultsText: l.modelNoResults,
      placeholder: l.modelChoose,
      value: selected,
      items: [
        for (final c in choices)
          TRSelectItem(
            value: c,
            label: c.model,
            description: providers[c.provider]!.name,
            leading: const Icon(LucideIcons.cpu),
          ),
      ],
      onValueChange: (choice) {
        if (choice != null && choice != selected && widget.enabled) widget.onChanged(choice);
      },
    );
    if (!partial) return select;
    final retry = TRIconButton(
      label: '${l.modelFailed} · ${l.routerRetry}',
      icon: const Icon(LucideIcons.refreshCw),
      appearance: TRAppearance.ghost,
      uiSize: widget.compact ? secondaryActionSize(context) : null,
      onPressed: widget.enabled ? _reload : null,
    );
    return Row(
      mainAxisSize: widget.compact ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: widget.compact ? CrossAxisAlignment.center : CrossAxisAlignment.end,
      spacing: TRSpacing.extraSmall,
      children: [
        widget.compact ? Flexible(child: select) : Expanded(child: select),
        retry,
      ],
    );
  }
}
