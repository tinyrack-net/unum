import '../action_roles.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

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

class ProviderHeaders extends StatefulWidget {
  const ProviderHeaders({
    super.key,
    required this.headers,
    required this.busy,
    this.onChanged,
    this.public = false,
  });
  final bool public;
  final List<ProviderHeader> headers;
  final bool busy;
  final VoidCallback? onChanged;
  @override
  State<ProviderHeaders> createState() => _ProviderHeadersState();
}

class _ProviderHeadersState extends State<ProviderHeaders> {
  void update(VoidCallback change) {
    setState(change);
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final headers = widget.headers;
    final busy = widget.busy;
    return TRFlowColumn.fields(
      mainAxisSize: MainAxisSize.max,
      children: [
        for (final h in headers)
          Row(
            key: ObjectKey(h),
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: TRLayoutGap.inline,
            children: [
              Expanded(
                child: TRTextField(
                  label: context.l10n.providerHeaderName,
                  controller: h.name,
                  onChanged: (_) => widget.onChanged?.call(),
                  enabled: !busy,
                ),
              ),
              Expanded(
                child: TRTextField(
                  label: context.l10n.mcpValue,
                  controller: h.value,
                  onChanged: (_) => widget.onChanged?.call(),
                  enabled: !busy,
                  obscureText: !widget.public,
                  maxLines: 1,
                ),
              ),
              TRIconButton(
                label: context.l10n.providerRemoveHeader,
                icon: const Icon(LucideIcons.trash2),
                onPressed: busy
                    ? null
                    : () => update(() {
                        headers.remove(h);
                        h.dispose();
                      }),
              ),
            ],
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TRButton(
            appearance: AppAction.alternative,
            leading: const Icon(LucideIcons.plus),
            onPressed: busy ? null : () => update(() => headers.add(ProviderHeader())),
            child: Text(context.l10n.providerAddHeader),
          ),
        ),
      ],
    );
  }
}
