import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../text_roles.dart';

class ProviderHeader {
  final name = TextEditingController();
  final value = TextEditingController();
  void dispose() {
    name.dispose();
    value.dispose();
  }
}

Map<String, String>? headerValues(List<ProviderHeader> headers) {
  final values = <String, String>{};
  for (final h in headers) {
    final k = h.name.text.trim().toLowerCase();
    if (k.isEmpty || h.value.text.trim().isEmpty || values.containsKey(k)) return null;
    values[k] = h.value.text;
  }
  return values;
}

List<Widget> providerHeaderRows(
  BuildContext context, {
  required List<ProviderHeader> headers,
  required bool busy,
  required VoidCallback onChanged,
  bool public = false,
}) {
  void update(VoidCallback change) {
    change();
    onChanged();
  }

  return [
    for (final h in headers) ...[
      TRTextField(
        key: ObjectKey(h.name),
        label: context.l10n.providerHeaderName,
        controller: h.name,
        onChanged: (_) => onChanged(),
        enabled: !busy,
        trailingAction: TRFieldAction(
          label: context.l10n.providerRemoveHeader,
          icon: LucideIcons.trash2,
          onPressed: busy
              ? null
              : () => update(() {
                  headers.remove(h);
                  h.dispose();
                }),
        ),
      ),
      TRTextField(
        key: ObjectKey(h.value),
        label: context.l10n.mcpValue,
        controller: h.value,
        onChanged: (_) => onChanged(),
        enabled: !busy,
        obscureText: !public,
        maxLines: 1,
      ),
    ],
    TRNavigationRow(
      label: AppText.support(context.l10n.providerAddHeader),
      disclosure: false,
      enabled: !busy,
      trailing: const Icon(LucideIcons.plus),
      onPressed: busy ? null : () => update(() => headers.add(ProviderHeader())),
    ),
  ];
}
