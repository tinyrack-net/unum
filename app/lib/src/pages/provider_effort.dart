import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../chat/model_effort.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';

/// A draft within the provider editor. A null level removes the default.
class ProviderEffortEditor extends StatefulWidget {
  const ProviderEffortEditor({
    required this.session,
    required this.provider,
    required this.initialModel,
    required this.efforts,
    required this.models,
    super.key,
  });
  final AppSession session;

  /// Null while the provider is unsaved, when its models are unknown.
  final String? provider;
  final String initialModel;
  final Map<String, String> efforts;
  final Set<String> models;

  @override
  State<ProviderEffortEditor> createState() => _ProviderEffortEditorState();
}

class _ProviderEffortEditorState extends State<ProviderEffortEditor> {
  late final initial = widget.efforts[widget.initialModel];
  late final model = TextEditingController(text: widget.initialModel);
  late String? level = initial;

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final id = model.text.trim();
    final editing = initial != null;
    final duplicate = !editing && widget.efforts.containsKey(id);
    final ids = widget.models.difference(widget.efforts.keys.toSet());
    final canApply = id.isNotEmpty && !duplicate && level != null;
    return AppEditor(
      title: Text(editing ? l.providerEditEffort : l.providerAddEffort),
      fields: {model: widget.initialModel},
      changed: level != initial,
      content: ModelOptionsBuilder(
        session: widget.session,
        choice: widget.provider == null ? null : (provider: widget.provider!, model: id),
        builder: (context, options) => TRSettingsForm(
          children: [
            if (editing)
              TRNavigationRow.staticContent(label: Text(l.modelIdentifier), description: Text(id))
            else ...[
              if (ids.isNotEmpty)
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  width: double.infinity,
                  label: l.modelAvailable,
                  searchable: true,
                  value: ids.contains(id) ? id : null,
                  items: [for (final value in ids) TRSelectItem(value: value, label: value)],
                  onValueChange: (value) {
                    if (value == null) return;
                    setState(() {
                      model.text = value;
                      level = null;
                    });
                  },
                ),
              TRTextField(
                label: l.modelIdentifier,
                controller: model,
                errorText: duplicate ? l.providerEffortDuplicate : null,
                onChanged: (_) => setState(() => level = null),
              ),
            ],
            effortSelect(
                  context,
                  options: options ?? const ModelOptions(),
                  value: level,
                  onChanged: (v) => setState(() => level = v),
                ) ??
                TRNavigationRow.staticContent(
                  label: Text(l.modelEffort),
                  description: Text(l.effortUnsupported),
                ),
          ],
        ),
      ),
      primaryAction: TRButton(
        intent: AppAction.commit,
        onPressed: canApply || (editing && level == null) ? () => Navigator.pop(context, (id, level)) : null,
        child: Text(l.commonApply),
      ),
    );
  }
}
