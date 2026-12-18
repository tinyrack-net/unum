import 'package:agent_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';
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
      });
      if (match != null) {
        _select(match.id, selected.model);
      } else {
        await _select(follow);
        if (mounted && selected.provider != null && provider == follow) {
          setState(() => warning = context.l10n.modelProviderRemoved);
        }
      }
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
    final effective = id == follow ? catalog!.defaultId : id;
    final p = catalog!.providers.where((p) => p.id == effective).firstOrNull;
    setState(() {
      provider = id;
      warning = null;
      model.text = current ?? p?.model ?? '';
      models = [];
      loading = p != null;
    });
    if (p == null) return;
    try {
      final options = await widget.session.api.providerModels(effective);
      if (mounted && request == generation) setState(() => models = options.toSet().toList());
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted && request == generation) {
        setState(() => warning = context.l10n.modelListFailed);
      }
    } finally {
      if (mounted && request == generation) setState(() => loading = false);
    }
  }

  void _apply() {
    if (provider != follow && model.text.trim().isEmpty) {
      setState(() => warning = context.l10n.modelIdRequired);
      return;
    }
    final value = window.text.trim();
    final n = int.tryParse(value);
    if (provider != follow && value.isNotEmpty && (n == null || n < 1024 || n > 100000000)) {
      setState(() => warning = context.l10n.modelWindowInvalid);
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
    final active = data?.providers.where((p) => p.id == data.defaultId).firstOrNull;
    return TRDialog(
      title: Text(context.l10n.modelChat),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          if (failure != null)
            Column(
              children: [
                ErrorAlert(failure!),
                TRButton(
                  onPressed: () {
                    setState(() => failure = null);
                    _load();
                  },
                  child: Text(context.l10n.routerRetry),
                ),
              ],
            )
          else if (data == null)
            LoadingRegion(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: TRSpacing.large,
                children: [
                  LoadingField(label: context.l10n.modelProvider),
                  const LoadingLine(.7),
                ],
              ),
            )
          else ...[
            TRSelect<String>.controlled(
              label: context.l10n.modelProvider,
              width: double.infinity,
              value: provider,
              items: [
                TRSelectItem(value: follow, label: context.l10n.environmentsServerDefault),
                for (final p in data.providers)
                  TRSelectItem(
                    value: p.id,
                    label: p.legacy ? context.l10n.providerInitial : p.name,
                    description: p.model,
                  ),
              ],
              onValueChange: (id) {
                if (id != null && id != provider) _select(id);
              },
            ),
            if (provider == follow && active != null)
              TRText(
                context.l10n.modelFollowingDefault(
                  active.legacy ? context.l10n.providerInitial : active.name,
                  active.model,
                ),
                color: TRTextColor.muted,
              ),
            if (loading) LoadingRegion(child: LoadingField(label: context.l10n.modelAvailable)),
            if (models.isNotEmpty)
              ValueListenableBuilder(
                valueListenable: model,
                builder: (context, value, _) => TRSelect<String>.controlled(
                  label: context.l10n.modelAvailable,
                  width: double.infinity,
                  value: models.contains(value.text) ? value.text : null,
                  placeholder: context.l10n.modelChoose,
                  searchable: true,
                  items: [for (final m in models) TRSelectItem(value: m, label: m)],
                  onValueChange: (v) {
                    if (v == null) return;
                    setState(() {
                      if (provider == follow) provider = data.defaultId;
                      model.text = v;
                    });
                  },
                ),
              ),
            if (provider != follow) ...[
              TRTextField(label: context.l10n.modelIdentifier, controller: model),
              TRTextField(
                label: context.l10n.modelWindow,
                placeholder: context.l10n.modelAutomatic,
                controller: window,
                keyboardType: TextInputType.number,
                helperText: context.l10n.modelNextMessage,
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
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: data == null ? null : _apply,
            child: Text(context.l10n.commonApply),
          ),
        ],
      ),
    );
  }
}
