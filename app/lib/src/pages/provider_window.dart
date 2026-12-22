import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../loading.dart';

/// A draft within the provider editor. A null token count removes the override.
class ProviderWindowEditor extends StatefulWidget {
  const ProviderWindowEditor({
    super.key,
    required this.initialModel,
    required this.overrides,
    required this.automatic,
    required this.models,
    required this.discover,
  });
  final String initialModel;
  final Map<String, int> overrides;
  final Map<String, AutomaticWindow> automatic;
  final Set<String> models;
  final Future<List<String>> Function()? discover;

  @override
  State<ProviderWindowEditor> createState() => _ProviderWindowEditorState();
}

class _ProviderWindowEditorState extends State<ProviderWindowEditor> {
  late final initial = widget.overrides[widget.initialModel];
  late final model = TextEditingController(text: widget.initialModel);
  late final tokens = TextEditingController(text: initial?.toString());
  late final discovery = widget.discover?.call();
  bool invalid = false;

  @override
  void dispose() {
    model.dispose();
    tokens.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final id = model.text.trim();
    final automatic = widget.automatic[id];
    final duplicate = initial == null && widget.overrides.containsKey(id);
    final editing = initial != null;
    void apply() {
      final count = int.tryParse(tokens.text.trim(), radix: 10);
      if (count == null || count < 1024 || count > 100000000) {
        setState(() => invalid = true);
        return;
      }
      Navigator.pop(context, (id, count));
    }

    return AppEditor(
      title: Text(editing ? l.providerEditWindow : l.providerAddWindow),
      fields: {model: widget.initialModel, tokens: initial?.toString() ?? ''},
      content: TRSettingsForm(
        children: [
          if (editing)
            TRText(id)
          else ...[
            if (discovery != null || widget.models.isNotEmpty)
              FutureBuilder<List<String>>(
                future: discovery,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return LoadingRegion(child: LoadingField(label: l.modelAvailable));
                  }
                  final ids = {...widget.models, ...?snapshot.data}..removeAll(widget.overrides.keys);
                  if (ids.isEmpty || snapshot.hasError) {
                    return TRText(
                      snapshot.hasError ? l.providerListFailed : l.providerNoModels,
                      variant: TRTextVariant.bodySm,
                      color: TRTextColor.muted,
                    );
                  }
                  return TRSelect<String>.controlled(
                    presentation: TRSelectPresentation.adaptive(context),
                    width: double.infinity,
                    label: l.modelAvailable,
                    searchable: true,
                    value: ids.contains(id) ? id : null,
                    items: [for (final value in ids) TRSelectItem(value: value, label: value)],
                    onValueChange: (value) {
                      if (value != null) setState(() => model.text = value);
                    },
                  );
                },
              ),
            TRTextField(
              label: l.modelIdentifier,
              controller: model,
              errorText: duplicate ? l.providerWindowDuplicate : null,
              onChanged: (_) => setState(() {}),
            ),
          ],
          if (automatic != null)
            TRText(
              [
                l.providerWindowAutomatic(NumberFormat.decimalPattern(l.localeName).format(automatic.window)),
                switch (automatic.windowSource) {
                  WindowSource.provider => l.contextWindowSourceProvider,
                  WindowSource.known => l.contextWindowSourceKnown,
                  WindowSource.fallback => l.contextWindowSourceFallback,
                  WindowSource.configured => l.contextWindowSourceConfigured,
                },
              ].join('\n'),
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          TRTextField(
            key: const ValueKey('provider-window-tokens'),
            label: l.providerWindowTokens,
            controller: tokens,
            keyboardType: TextInputType.number,
            errorText: invalid ? l.providerWindowRange : null,
            onChanged: (_) {
              if (invalid) setState(() => invalid = false);
            },
          ),
          Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              for (final count in [128000, 200000, 1000000])
                TRButton(
                  appearance: TRAppearance.outline,
                  onPressed: () => setState(() {
                    tokens.text = count.toString();
                    invalid = false;
                  }),
                  child: Text(count == 1000000 ? '1M' : '${count ~/ 1000}K'),
                ),
            ],
          ),
          if (editing)
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, (id, null)),
              child: Text(l.providerWindowReset),
            ),
        ],
      ),
      primaryAction: TRButton(
        intent: TRIntent.primary,
        onPressed: id.isEmpty || duplicate ? null : apply,
        child: Text(l.commonApply),
      ),
    );
  }
}
