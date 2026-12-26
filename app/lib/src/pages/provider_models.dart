import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../chat/model_effort.dart';
import '../chat/model_picker.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../text_roles.dart';
import '../widgets.dart';

typedef ModelTuning = ({String model, int? window, String? effort});

/// One row per model with its own context window or thinking level.
class ModelTuningSection extends StatelessWidget {
  const ModelTuningSection({
    required this.windows,
    required this.efforts,
    required this.busy,
    required this.onEdit,
    super.key,
  });
  final Map<String, int> windows;
  final Map<String, String> efforts;
  final bool busy;

  /// Null adds a model.
  final ValueChanged<String?> onEdit;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    return Section.list(
      title: l.providerModelSettings,
      children: [
        for (final id in {...windows.keys, ...efforts.keys})
          TRNavigationRow(
            label: TRText.inherit(id, maxLines: 2, overflow: TextOverflow.ellipsis),
            description: Text(
              [
                if (efforts[id] case final level?) '${l.modelEffort}: ${effortLabel(l, level)}',
                if (windows[id] case final count?) l.providerWindowCount(numbers.format(count)),
              ].join(' · '),
            ),
            enabled: !busy,
            onPressed: busy ? null : () => onEdit(id),
          ),
        TRNavigationRow(
          key: const ValueKey('provider-add-model'),
          disclosure: false,
          trailing: const Icon(LucideIcons.plus),
          label: AppText.support(l.modelChoose),
          enabled: !busy,
          onPressed: busy ? null : () => onEdit(null),
        ),
      ],
    );
  }
}

/// A draft within the provider editor. Null values follow the automatic ones.
class ModelTuningEditor extends StatefulWidget {
  const ModelTuningEditor({
    required this.session,
    required this.provider,
    required this.windows,
    required this.efforts,
    this.model,
    super.key,
  });
  final AppSession session;
  final LlmProviderView provider;
  final Map<String, int> windows;
  final Map<String, String> efforts;
  final String? model;

  @override
  State<ModelTuningEditor> createState() => _ModelTuningEditorState();
}

class _ModelTuningEditorState extends State<ModelTuningEditor> {
  static const _custom = -1;
  static const _sizes = [128000, 200000, 1000000];
  late final model = TextEditingController(text: widget.model);
  late int? window = widget.windows[widget.model];
  late String? effort = widget.efforts[widget.model];
  late final tokens = TextEditingController();
  bool typing = false, manual = false, invalid = false;
  List<String>? models;
  bool failed = false;

  bool get editing => widget.model != null;
  String get id => model.text.trim();
  bool _configured(String id) => widget.windows.containsKey(id) || widget.efforts.containsKey(id);
  bool get configured => _configured(id);

  @override
  void initState() {
    super.initState();
    if (!editing) _load();
  }

  Future<void> _load() async {
    final queries = widget.session.queries;
    try {
      final result = await queries.fetch(
        queries.models(widget.provider.id),
        staleTime: const Duration(minutes: 5),
      );
      if (!mounted) return;
      setState(() {
        models = result;
        // The endpoint has no list to choose from.
        if (result.isEmpty) manual = true;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.unauthorized) return widget.session.unauthorized();
      setState(() {
        models = const [];
        failed = true;
      });
    }
  }

  @override
  void dispose() {
    model.dispose();
    tokens.dispose();
    super.dispose();
  }

  void apply() {
    if (id.isEmpty || (!editing && configured) || ModalRoute.isCurrentOf(context) == false) return;
    var size = window;
    if (typing) {
      size = int.tryParse(tokens.text.trim(), radix: 10);
      if (size == null || size < 1024 || size > 100000000) return setState(() => invalid = true);
    }
    if (!editing && size == null && effort == null) return;
    Navigator.pop<ModelTuning>(context, (model: id, window: size, effort: effort));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    final automatic = widget.provider.automaticWindows[id];
    final duplicate = !editing && configured;
    String size(int count) => l.providerWindowCount(numbers.format(count));
    final ready = id.isNotEmpty && !duplicate && (editing || typing || window != null || effort != null);
    return AppEditor(
      title: Text(editing ? widget.model! : l.providerModelSettings),
      fields: {model: widget.model ?? '', tokens: ''},
      changed: window != widget.windows[widget.model] || effort != widget.efforts[widget.model] || typing,
      content: ModelOptionsBuilder(
        session: widget.session,
        choice: id.isEmpty || manual ? null : (provider: widget.provider.id, model: id),
        builder: (context, options) => TRFlowColumn.related(
          children: [
            TRSettingsForm(
              children: [
                if (!editing)
                  ...modelIdRows(
                    context,
                    id: model,
                    models: models?.where((m) => !_configured(m)).toList(),
                    manual: manual,
                    enabled: true,
                    canList: failed || (models?.isNotEmpty ?? true),
                    errorText: duplicate ? l.providerModelDuplicate : null,
                    onManual: (value) => setState(() {
                      manual = value;
                      model.clear();
                      effort = null;
                    }),
                    onChanged: () => setState(() => effort = null),
                    onSubmitted: apply,
                  ),
                if (failed && !manual)
                  TRNavigationRow(
                    label: Text(l.modelFailed),
                    description: Text(l.routerRetry),
                    disclosure: false,
                    onPressed: () {
                      setState(() {
                        failed = false;
                        models = null;
                      });
                      _load();
                    },
                  ),
                if (id.isNotEmpty) ...[
                  effortSelect(
                        context,
                        options: options ?? const ModelOptions(),
                        value: effort,
                        onChanged: (v) => setState(() => effort = v),
                      ) ??
                      TRNavigationRow.staticContent(
                        label: Text(l.modelEffort),
                        description: Text(l.effortUnsupported),
                      ),
                  TRSelect<int>.controlled(
                    key: const ValueKey('provider-window'),
                    presentation: TRSelectPresentation.adaptive(context),
                    width: double.infinity,
                    inlineValue: true,
                    label: l.providerWindowTokens,
                    value: typing ? _custom : window ?? 0,
                    items: [
                      TRSelectItem(value: 0, label: l.effortAuto),
                      for (final count in {..._sizes, ?window})
                        TRSelectItem(value: count, label: size(count)),
                      TRSelectItem(value: _custom, label: l.providerWindowCustom),
                    ],
                    onValueChange: (value) {
                      if (value == null) return;
                      setState(() {
                        typing = value == _custom;
                        invalid = false;
                        if (!typing) {
                          window = value == 0 ? null : value;
                          tokens.clear();
                        }
                      });
                    },
                  ),
                  if (typing)
                    TRTextField(
                      key: const ValueKey('provider-window-tokens'),
                      inlineValue: true,
                      autofocus: true,
                      label: l.providerWindowCustom,
                      controller: tokens,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      errorText: invalid ? l.providerWindowRange : null,
                      onChanged: (_) {
                        if (invalid) setState(() => invalid = false);
                      },
                      onSubmitted: (_) => apply(),
                    ),
                ],
              ],
            ),
            if (automatic != null)
              AppText.support(
                [
                  l.providerWindowAutomatic(numbers.format(automatic.window)),
                  switch (automatic.windowSource) {
                    WindowSource.provider => l.contextWindowSourceProvider,
                    WindowSource.known => l.contextWindowSourceKnown,
                    WindowSource.fallback => l.contextWindowSourceFallback,
                    WindowSource.configured => l.contextWindowSourceConfigured,
                  },
                ].join('\n'),
              ),
          ],
        ),
      ),
      primaryAction: TRButton(
        intent: AppAction.commit,
        onPressed: ready ? apply : null,
        child: Text(l.commonApply),
      ),
    );
  }
}
