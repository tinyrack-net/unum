import '../action_roles.dart';
import '../queries.dart';

import 'dart:async';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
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
    this.compact = false,
    this.controller,
    this.label,
    this.agents = const [],
    this.agent,
    this.onAgent,
  });
  final AppSession session;
  final ModelChoice? value;
  final ValueChanged<ModelChoice> onChanged;
  final bool enabled;

  /// The chat header icon instead of a form field.
  final TRSelectController? controller;
  final bool compact;
  final String? label;
  final List<AgentProfile> agents;
  final AgentProfile? agent;
  final ValueChanged<AgentProfile>? onAgent;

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
    final mixed = widget.agents.isNotEmpty;
    final label = widget.label ?? (mixed ? [l.chatAgentModel, ?widget.agent?.name].join(' · ') : l.modelChat);
    final data = catalog;
    if (loading) {
      return LoadingRegion(
        child: widget.compact
            ? LoadingSlot(
                TRIconButton(
                  label: label,
                  icon: const Icon(LucideIcons.cpu),
                  appearance: AppAction.auxiliary,
                  onPressed: null,
                ),
              )
            : TRSettingsGroup(
                children: [
                  TRNavigationRow.staticContent(label: Text(label), description: const LoadingLine(.5)),
                ],
              ),
      );
    }
    if (data == null) {
      if (widget.compact) {
        return TRIconButton(
          label: '${l.modelFailed} · ${l.routerRetry}',
          icon: const Icon(LucideIcons.refreshCw),
          appearance: AppAction.auxiliary,
          onPressed: widget.enabled ? _reload : null,
        );
      }
      return TRButton(
        appearance: AppAction.retry,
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
    final modelItems = [
      for (final c in choices)
        TRSelectItem<ModelChoice>(
          value: c,
          label: c.model,
          description: providers[c.provider]!.name,
          leading: const Icon(LucideIcons.cpu),
        ),
    ];
    TRSelect<T> menu<T>(T? value, List<TRSelectItem<T>> items) => TRSelect<T>.controlled(
      controller: widget.controller,
      enabled: widget.enabled,
      label: widget.compact ? null : label,
      width: widget.compact ? null : double.infinity,
      appearance: widget.compact ? TRFieldAppearance.ghost : TRFieldAppearance.solid,
      iconTrigger: widget.compact ? (icon: LucideIcons.cpu, label: label) : null,
      presentation: TRSelectPresentation.adaptive(
        context,
        layer: widget.compact
            ? const TRSelectLayerPresentation(
                placement: TRLayerPlacement.bottomEnd,
                width: TRLayerWidth.fixed(TRMeasurements.measureXl),
              )
            : const TRSelectLayerPresentation(),
      ),
      searchable: true,
      searchPlaceholder: mixed ? l.chatAgentSearch : l.modelSearch,
      noResultsText: mixed ? l.commandNone : l.modelNoResults,
      placeholder: l.modelChoose,
      value: value,
      items: items,
      onValueChange: (choice) {
        if (!widget.enabled) return;
        if (choice is AgentProfile) {
          // Reselecting the active profile also clears a manual model override.
          widget.onAgent?.call(choice);
        } else if (choice is ModelChoice && choice != selected) {
          widget.onChanged(choice);
        }
      },
    );
    final select = mixed
        ? menu<Object>(selected, [
            for (final a in widget.agents)
              TRSelectItem<AgentProfile>(
                value: a,
                label: a.name,
                description: [
                  l.chatAgentLabel,
                  ?a.model?.model ?? fallback?.model,
                  if (a.description.isNotEmpty) a.description,
                ].join(' · '),
                leading: const Icon(LucideIcons.bot),
                trailing: a.id == widget.agent?.id ? const Icon(LucideIcons.check) : null,
              ),
            ...modelItems,
          ])
        : menu<ModelChoice>(selected, modelItems);
    if (!partial) return widget.compact ? select : TRSettingsForm(children: [select]);
    final retry = TRIconButton(
      label: '${l.modelFailed} · ${l.routerRetry}',
      icon: const Icon(LucideIcons.refreshCw),
      appearance: AppAction.auxiliary,
      onPressed: widget.enabled ? _reload : null,
    );
    if (!widget.compact) {
      return TRSettingsForm(
        children: [
          select,
          TRNavigationRow(
            label: Text(l.modelFailed),
            description: Text(l.routerRetry),
            disclosure: false,
            onPressed: widget.enabled ? _reload : null,
          ),
        ],
      );
    }
    return Row(mainAxisSize: MainAxisSize.min, spacing: TRLayoutGap.toolbar, children: [retry, select]);
  }
}
