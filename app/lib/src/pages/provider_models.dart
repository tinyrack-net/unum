import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../chat/model_effort.dart';
import '../chat/model_picker.dart';
import '../core_client.dart';
import '../settings_framework.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../text_roles.dart';
import '../widgets.dart';

typedef ModelTuning = ({String model, int? window, int? input, int? output, String? effort});

/// One row per model with its own token limits or thinking level.
class ModelTuningSection extends StatelessWidget {
  const ModelTuningSection({
    required this.windows,
    required this.inputs,
    required this.outputs,
    required this.efforts,
    required this.busy,
    required this.onEdit,
    super.key,
  });
  final Map<String, int> windows, inputs, outputs;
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
        for (final id in {...windows.keys, ...inputs.keys, ...outputs.keys, ...efforts.keys})
          TRNavigationRow(
            label: TRText.inherit(id, maxLines: 2, overflow: TextOverflow.ellipsis),
            description: Text(
              [
                if (efforts[id] case final level?) '${l.modelEffort}: ${effortLabel(l, level)}',
                if (windows[id] case final count?) l.providerWindowCount(numbers.format(count)),
                if (inputs[id] case final count?) '${l.providerMaxInput}: ${numbers.format(count)}',
                if (outputs[id] case final count?) '${l.providerMaxOutput}: ${numbers.format(count)}',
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
    required this.inputs,
    required this.outputs,
    required this.efforts,
    this.model,
    this.confirmProviderExit,
    super.key,
  });
  final AppSession session;
  final LlmProviderView provider;
  final Map<String, int> windows, inputs, outputs;
  final Map<String, String> efforts;
  final String? model;
  final Future<bool> Function()? confirmProviderExit;

  @override
  State<ModelTuningEditor> createState() => _ModelTuningEditorState();
}

class _ModelTuningEditorState extends State<ModelTuningEditor> with SettingsEditorController {
  @override
  bool get saving => false;
  @override
  bool get dirty => !editing
      ? model.text.isNotEmpty ||
            window != null ||
            typing ||
            input.text.isNotEmpty ||
            output.text.isNotEmpty ||
            effort != null
      : !valid ||
            value !=
                (
                  model: widget.model!,
                  window: widget.windows[widget.model],
                  input: widget.inputs[widget.model],
                  output: widget.outputs[widget.model],
                  effort: widget.efforts[widget.model],
                );

  static const _custom = -1;
  static const _sizes = [128000, 200000, 1000000];
  late final model = TextEditingController(text: widget.model);
  late int? window = widget.windows[widget.model];
  late String? effort = widget.efforts[widget.model];
  late final tokens = TextEditingController();
  late final input = TextEditingController(text: widget.inputs[widget.model]?.toString());
  late final output = TextEditingController(text: widget.outputs[widget.model]?.toString());
  bool typing = false, manual = false;
  List<String>? models;
  bool failed = false, showErrors = false;

  bool get editing => widget.model != null;
  String get id => model.text.trim();
  bool _configured(String id) =>
      widget.windows.containsKey(id) ||
      widget.inputs.containsKey(id) ||
      widget.outputs.containsKey(id) ||
      widget.efforts.containsKey(id);
  bool get configured => _configured(id);

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.provider);
    if (!editing) _load();
  }

  // Switching categories leaves both drafts. Back inside tuning only leaves this one.
  @override
  Future<bool> confirmExit() =>
      dirty ? super.confirmExit() : widget.confirmProviderExit?.call() ?? Future.value(true);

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
    input.dispose();
    output.dispose();
    super.dispose();
  }

  int? _read(TextEditingController field) => int.tryParse(field.text.trim(), radix: 10);

  bool _invalid(TextEditingController field) {
    if (field.text.trim().isEmpty) return field == tokens && typing;
    final count = _read(field);
    return count == null || count < (field == output ? 1 : 1024) || count > 100000000;
  }

  ModelTuning get value => (
    model: id,
    window: typing ? _read(tokens) : window,
    input: _read(input),
    output: _read(output),
    effort: effort,
  );

  bool get hasSetting =>
      editing || value.window != null || value.input != null || value.output != null || effort != null;
  bool get invalidLimits => [input, output, if (typing) tokens].any(_invalid);

  bool get valid => id.isNotEmpty && (editing || !configured) && !invalidLimits && hasSetting;

  void revealErrors() {
    if (!mounted || !dirty || valid || ModalRoute.isCurrentOf(context) != true) return;
    setState(() => showErrors = true);
  }

  void apply() {
    if (!mounted || !dirty || ModalRoute.isCurrentOf(context) != true) return;
    if (!valid) return revealErrors();
    Navigator.pop<ModelTuning>(context, value);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    Widget limit(TextEditingController field, String label, int? automatic) => TRTextField(
      key: ValueKey(field == input ? 'provider-input' : 'provider-output'),
      inlineValue: true,
      label: label,
      placeholder: automatic == null
          ? l.providerLimitMissing
          : l.providerLimitAuto(numbers.format(automatic)),
      controller: field,
      keyboardType: TextInputType.number,
      textInputAction: TextInputAction.done,
      reserveErrorSpace: true,
      errorText: showErrors && _invalid(field)
          ? (field == output ? l.providerOutputRange : l.providerWindowRange)
          : null,
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => apply(),
    );
    final modelError = !showErrors
        ? null
        : id.isEmpty
        ? l.modelMissing
        : configured
        ? l.providerModelDuplicate
        : null;
    String size(int count) => l.providerWindowCount(numbers.format(count));
    return PopScope<ModelTuning>(
      canPop: !dirty,
      onPopInvokedWithResult: (popped, _) async {
        if (!popped &&
            await super.confirmExit() &&
            context.mounted &&
            ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context);
        }
      },
      child: SettingsPage(
        leading: TRIconButton(
          label: l.commonBack,
          icon: const Icon(LucideIcons.arrowLeft),
          appearance: AppAction.auxiliary,
          onPressed: () => Navigator.maybePop(context),
        ),
        heading: SettingsHeading.secondary(
          editing ? widget.model! : l.providerModelSettings,
          readingColumn: true,
        ),
        pattern: Editing(
          label: l.commonApply,
          dirty: dirty,
          valid: valid,
          onInvalidSubmit: revealErrors,
          save: apply,
          busy: false,
        ),
        children: [
          ModelOptionsBuilder(
            session: widget.session,
            choice: id.isEmpty || manual ? null : (provider: widget.provider.id, model: id),
            builder: (context, options) {
              final automatic = options?.automaticWindow ?? widget.provider.automaticWindows[id];
              return TRFlowColumn.related(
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
                          errorText: modelError,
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
                            reserveErrorSpace: true,
                            errorText: showErrors && _invalid(tokens) ? l.providerWindowRange : null,
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (_) => apply(),
                          ),
                        limit(
                          input,
                          l.providerMaxInput,
                          options?.automaticInput ?? widget.provider.automaticInputs[id],
                        ),
                        limit(
                          output,
                          l.providerMaxOutput,
                          options?.automaticOutput ?? widget.provider.automaticOutputs[id],
                        ),
                      ],
                    ],
                  ),
                  if (showErrors && modelError == null && !invalidLimits && !hasSetting)
                    Semantics(liveRegion: true, child: AppText.error(l.providerModelSettingRequired)),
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
              );
            },
          ),
        ],
      ),
    );
  }
}
