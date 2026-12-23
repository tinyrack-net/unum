import 'dart:async';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../demo/demo_session.dart' show DemoActions;
import '../l10n/localization.dart';
import '../queries.dart';
import '../session.dart';
import 'chat_layout.dart';
import 'model_effort.dart';
import 'model_picker.dart';

/// Opens the setup panel from a keyboard shortcut or the command center.
class ChatSetupController {
  VoidCallback? _open;
  bool Function()? _isOpen;
  bool get ready => _open != null;
  bool get isOpen => _isOpen?.call() ?? false;
  void open() => _open?.call();
}

/// The agent, model and thinking level of the next message, behind one header
/// button: a popover on wide screens, a bottom sheet on phones.
///
/// The agent supplies the other two. Choosing an agent drops what was set
/// over the previous one; choosing a model drops the thinking level, because
/// levels differ between models.
class ChatSetup extends StatefulWidget {
  const ChatSetup({
    required this.session,
    required this.agents,
    required this.agent,
    required this.selection,
    required this.onChanged,
    this.controller,
    this.enabled = true,
    super.key,
  });
  final AppSession session;
  final List<AgentProfile> agents;
  final AgentProfile? agent;

  /// The conversation's own choice. Null follows the agent.
  final ModelSelection? selection;
  final ValueChanged<ModelSelection> onChanged;
  final ChatSetupController? controller;
  final bool enabled;

  @override
  State<ChatSetup> createState() => _ChatSetupState();
}

class _ChatSetupState extends State<ChatSetup> {
  final _popover = TRPopoverController();
  // The popover and the sheet live outside this subtree.
  late final _panel = ValueNotifier(widget);
  LlmProviders? _providers;
  ModalRoute<void>? _drawer;

  @override
  void initState() {
    super.initState();
    _attach();
    _providers = widget.session.queries.peek(Queries.providers);
    unawaited(_load());
  }

  void _attach() {
    widget.controller?._open = _show;
    widget.controller?._isOpen = () => _popover.isOpen || (_drawer?.isActive ?? false);
  }

  Future<void> _load() async {
    try {
      final data = await widget.session.queries.fetch(Queries.providers);
      if (mounted) setState(() => _providers = data);
    } on ApiException catch (e) {
      // The model field reports the failure and offers a retry.
      if (mounted && e.unauthorized) await widget.session.unauthorized();
    }
  }

  @override
  void didUpdateWidget(ChatSetup oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _panel.value = widget;
    });
  }

  @override
  void dispose() {
    final controller = widget.controller;
    // A replacement may already have attached itself.
    if (controller?._open == _show) {
      controller!._open = null;
      controller._isOpen = null;
    }
    final route = _drawer;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    _panel.dispose();
    _popover.dispose();
    super.dispose();
  }

  bool _small(BuildContext context) => MediaQuery.sizeOf(context).width < TRBreakpoints.compact;

  void _show() {
    if (!widget.enabled) return;
    if (!_small(context)) {
      _popover.toggle();
      return;
    }
    FocusScope.of(context).unfocus();
    showTRDrawer<void>(
      context: context,
      builder: (context) {
        _drawer = ModalRoute.of<void>(context);
        return TRDrawer(title: Text(context.l10n.chatSetup), content: _content());
      },
    );
  }

  /// The model the agent leads to without a choice in this conversation.
  ModelChoice? _inherited(ChatSetup w) {
    if (w.agent?.model case ModelSelection(:final provider?, :final model?)) {
      return (provider: provider, model: model);
    }
    final fallback = _providers?.providers.where((p) => p.id == _providers!.defaultId).firstOrNull;
    return fallback == null ? null : (provider: fallback.id, model: fallback.model);
  }

  ModelChoice? _chosen(ChatSetup w) => switch (w.selection) {
    ModelSelection(:final provider?, :final model?) => (provider: provider, model: model),
    _ => null,
  };

  bool _modelChanged(ChatSetup w) {
    final chosen = _chosen(w), inherited = _inherited(w);
    return chosen != null && inherited != null && chosen != inherited;
  }

  void _choose(ChatSetup w, ModelChoice choice, {String? effort}) {
    final agent = w.agent;
    w.onChanged(
      effort == null && agent != null && choice == _inherited(w)
          ? ModelSelection.agent(agent.id)
          : ModelSelection(
              choice.provider,
              choice.model,
              agentId: agent?.id ?? w.selection?.agentId,
              effort: effort,
            ),
    );
  }

  Widget _content() => ValueListenableBuilder(
    valueListenable: _panel,
    builder: (context, w, _) {
      final l = context.l10n;
      final agent = w.agent;
      final changed = _modelChanged(w);
      final choice = _chosen(w) ?? _inherited(w);
      return ModelOptionsBuilder(
        session: w.session,
        choice: choice,
        builder: (context, options) {
          final effort = w.selection?.effort;
          final fromAgent = changed ? null : agent?.model?.effort;
          return ModelSelect(
            session: w.session,
            value: choice,
            label: l.modelName,
            enabled: w.enabled,
            helperText: agent == null
                ? null
                : changed
                ? l.setupChosen
                : l.setupFromAgent,
            onChanged: (choice) => _choose(w, choice),
            before: [
              if (agent != null)
                TRSelect<String>.controlled(
                  enabled: w.enabled,
                  label: l.chatAgentLabel,
                  width: double.infinity,
                  presentation: TRSelectPresentation.adaptive(context),
                  searchable: w.agents.length > 7,
                  searchPlaceholder: l.setupAgentSearch,
                  noResultsText: l.commandNone,
                  value: agent.id,
                  items: [
                    for (final a in w.agents)
                      TRSelectItem(
                        value: a.id,
                        label: a.name,
                        description: a.description.isEmpty ? null : a.description,
                        leading: const Icon(LucideIcons.bot),
                      ),
                  ],
                  onValueChange: (id) {
                    if (id != null && id != agent.id) w.onChanged(ModelSelection.agent(id));
                  },
                ),
            ],
            after: [
              ?effortSelect(
                context,
                options: options,
                value: effort,
                inherited: fromAgent ?? options?.defaultEffort,
                enabled: w.enabled,
                helperText: effort != null
                    ? l.setupChosen
                    : fromAgent != null
                    ? l.setupFromAgent
                    : options?.defaultEffort != null
                    ? l.setupFromModel
                    : l.setupFromProvider,
                onChanged: (level) {
                  if (choice != null) _choose(w, choice, effort: level);
                },
              ),
              if (agent != null && (changed || effort != null))
                TRNavigationRow(
                  label: Text(l.setupReset),
                  disclosure: false,
                  onPressed: w.enabled ? () => w.onChanged(ModelSelection.agent(agent.id)) : null,
                ),
            ],
          );
        },
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final changed = _modelChanged(widget) || widget.selection?.effort != null;
    final model = (_chosen(widget) ?? _inherited(widget))?.model;
    final trigger = Stack(
      children: [
        TRIconButton(
          label: [l.chatSetup, ?widget.agent?.name, ?model, if (changed) l.setupChosen].join(' · '),
          icon: const Icon(LucideIcons.slidersHorizontal),
          appearance: AppAction.auxiliary,
          onPressed: widget.enabled ? _show : null,
        ),
        if (changed)
          PositionedDirectional(
            top: ChatLayout.setupMarkInset,
            end: ChatLayout.setupMarkInset,
            child: IgnorePointer(
              child: SizedBox.square(
                dimension: ChatLayout.setupMark,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: context.tinyrackTheme.primary, shape: BoxShape.circle),
                ),
              ),
            ),
          ),
      ],
    );
    if (widget.enabled) {
      for (final scene in const ['chat.setup', 'chat.setup.custom']) {
        widget.session.onScenario(context, scene, _show);
      }
    }
    if (_small(context)) return trigger;
    return TRPopover(
      controller: _popover,
      placement: TRLayerPlacement.bottomEnd,
      layerSize: const TRLayerSize(width: TRLayerWidth.fixed(TRMeasurements.measureXl)),
      title: Text(l.chatSetup),
      trigger: trigger,
      content: _content(),
    );
  }
}
