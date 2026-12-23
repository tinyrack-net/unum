import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';
import 'model_picker.dart';

/// Offered when the server cannot tell which levels a model accepts.
const _commonEfforts = ['low', 'medium', 'high'];

/// Known levels are translated; anything else is the provider's own word.
String effortLabel(AppLocalizations l, String level) => switch (level) {
  'none' => l.effortNone,
  'minimal' => l.effortMinimal,
  'low' => l.effortLow,
  'medium' => l.effortMedium,
  'high' => l.effortHigh,
  'xhigh' => l.effortXhigh,
  'max' => l.effortMax,
  _ => level,
};

/// Loads what [choice] accepts. The builder gets null until it is known.
/// Servers without this endpoint report no levels, which hides the setting.
class ModelOptionsBuilder extends StatefulWidget {
  const ModelOptionsBuilder({required this.session, required this.choice, required this.builder, super.key});
  final AppSession session;
  final ModelChoice? choice;
  final Widget Function(BuildContext context, ModelOptions? options) builder;

  @override
  State<ModelOptionsBuilder> createState() => _ModelOptionsBuilderState();
}

class _ModelOptionsBuilderState extends State<ModelOptionsBuilder> {
  ModelOptions? options;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(ModelOptionsBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.choice != widget.choice) _load();
  }

  void _load() {
    final choice = widget.choice;
    final queries = widget.session.queries;
    options = choice == null || choice.model.isEmpty
        ? null
        : queries.peek(queries.modelOptions(choice.provider, choice.model));
    if (choice != null && choice.model.isNotEmpty) unawaited(_fetch(choice));
  }

  Future<void> _fetch(ModelChoice choice) async {
    final queries = widget.session.queries;
    ModelOptions result;
    try {
      result = await queries.fetch(queries.modelOptions(choice.provider, choice.model));
    } on ApiException catch (e) {
      if (e.unauthorized) {
        if (mounted) await widget.session.unauthorized();
        return;
      }
      result = const ModelOptions(efforts: []);
    }
    if (mounted && widget.choice == choice) setState(() => options = result);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, options);
}

/// The thinking level field, or null when the model has no levels. An empty
/// value inherits [inherited], which is null when the provider decides.
TRSelect<String>? effortSelect(
  BuildContext context, {
  required ModelOptions? options,
  required String? value,
  required ValueChanged<String?> onChanged,
  String? inherited,
  String? helperText,
  bool enabled = true,
}) {
  final levels = options?.efforts ?? _commonEfforts;
  // A saved level stays visible, so it can be cleared on a model without any.
  if (value == null && (options == null || levels.isEmpty)) return null;
  final l = context.l10n;
  return TRSelect<String>.controlled(
    enabled: enabled,
    label: l.modelEffort,
    helperText: helperText,
    width: double.infinity,
    presentation: TRSelectPresentation.adaptive(context),
    value: value ?? '',
    items: [
      TRSelectItem(
        value: '',
        label: inherited == null ? l.effortAuto : '${l.effortAuto} · ${effortLabel(l, inherited)}',
      ),
      for (final level in {...levels, ?value}) TRSelectItem(value: level, label: effortLabel(l, level)),
    ],
    onValueChange: (level) {
      if (level != null) onChanged(level.isEmpty ? null : level);
    },
  );
}
