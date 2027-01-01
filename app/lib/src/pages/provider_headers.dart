import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';

class ProviderHeader {
  final nameKey = GlobalKey(), valueKey = GlobalKey();
  final name = TextEditingController();
  final value = TextEditingController();
  void dispose() {
    name.dispose();
    value.clear();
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

// Keep slot names out of public text. Secret values live exclusively in the
// form's write-only controllers, never in the template or its undo history.
final _slot = RegExp(r'^um-secret-([0-9]+)$');
final _variable = RegExp(r'\$(?:\$|\{([A-Za-z0-9_]+)\}|([A-Za-z0-9_]+))?');
String? slotVariable(String name) {
  final number = _slot.firstMatch(name)?.group(1);
  return number == null ? null : 'SECRET_$number';
}

Iterable<String> headerVariables(String text) sync* {
  for (final m in _variable.allMatches(text)) {
    if (m[0] != r'$$') yield m[1] ?? m[2] ?? '';
  }
}

Map<String, String> _variables(AppLocalizations l) => {
  'MODEL_ID': l.modelIdentifier,
  'SESSION_ID': l.providerSessionId,
  'REQUEST_ID': l.providerRequestId,
  'MESSAGE_ID': l.providerMessageId,
  'RUN_ID': l.providerRunId,
};

String _expression(String variable) => '\${$variable}';

bool validHeaderName(String name) =>
    RegExp(r"^[a-z0-9!#$%&'*+.^_`|~-]+$").hasMatch(name) &&
    !name.startsWith('proxy-') &&
    !name.startsWith('um-secret-') &&
    !const {
      'token',
      'host',
      'content-type',
      'content-length',
      'connection',
      'transfer-encoding',
      'upgrade',
      'te',
      'trailer',
      'expect',
      'accept-encoding',
      'keep-alive',
      'x-bf-mcp-include-tools',
      'x-bf-mcp-include-clients',
    }.contains(name);

/// A single set of checks drives both submission and the inline messages.
class HeaderDraft {
  HeaderDraft({
    required this.templates,
    required this.secrets,
    required this.kept,
    required this.removed,
    required this.authName,
  });
  final List<ProviderHeader> templates, secrets;
  final List<String> kept;
  final Set<String> removed;
  final String authName;
  Iterable<String> get legacy => kept.where((name) => slotVariable(name) == null && !removed.contains(name));
  Map<String, String> get slots => {
    for (final name in kept) ?slotVariable(name): name,
    for (final s in secrets)
      if (s.value.text.isNotEmpty) ?slotVariable(s.name.text): s.name.text,
  };
  Set<String> get used => templates.expand((h) => headerVariables(h.value.text)).toSet();
  void prune() {
    final active = used;
    secrets.removeWhere((s) {
      if (active.contains(slotVariable(s.name.text))) return false;
      s.dispose();
      return true;
    });
  }

  Map<TextEditingController, String> errors(AppLocalizations l) {
    final known = {..._variables(l).keys, 'API_KEY', ...slots.keys};
    final names = legacy.toSet();
    final result = <TextEditingController, String>{};
    for (final h in templates) {
      final k = h.name.text.trim().toLowerCase();
      if (!validHeaderName(k) || !names.add(k)) {
        result[h.name] = l.providerHeaderWrongName;
      } else if (k == authName || (k == 'authorization' && authName.isNotEmpty)) {
        result[h.name] = l.providerHeaderConflict;
      }
      final v = h.value.text;
      final ids = headerVariables(v).toSet();
      if (v.trim().isEmpty || v.length > 8192 || v.codeUnits.any((c) => c < 32 || c >= 127)) {
        result[h.value] = l.providerHeaderWrongValue;
      } else if (!known.containsAll(ids)) {
        result[h.value] = l.providerHeaderReferenceMissing;
      } else if (const {'authorization', 'x-api-key', 'x-goog-api-key', 'cookie'}.contains(k) &&
          !ids.any((id) => id == 'API_KEY' || id.startsWith('SECRET_'))) {
        result[h.value] = l.providerHeaderSecretRequired;
      }
    }
    return result;
  }

  Map<String, String> get changes => {
    for (final key in removed)
      if (kept.contains(key)) key: '',
    for (final s in secrets)
      if (used.contains(slotVariable(s.name.text)) && s.value.text.isNotEmpty) s.name.text: s.value.text,
  };
}

Future<String?> _secret(BuildContext context) {
  final l = context.l10n;
  var value = '';
  return showTRDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) {
        void submit() {
          if (value.trim().isNotEmpty) Navigator.pop(ctx, value);
        }

        return AppEditor(
          title: Text(l.providerNewSecret),
          changed: value.isNotEmpty,
          content: TRSettingsForm(
            children: [
              TRTextField(
                label: l.providerHiddenValue,
                obscureText: true,
                autofillHints: const [],
                textInputAction: TextInputAction.done,
                autofocus: true,
                maxLines: 1,
                onChanged: (v) => update(() => value = v),
                onSubmitted: (_) => submit(),
              ),
            ],
          ),
          primaryAction: TRButton(
            intent: AppAction.commit,
            onPressed: value.trim().isEmpty ? null : submit,
            child: Text(l.providerInsert),
          ),
        );
      },
    ),
  );
}

Map<String, String> _labels(AppLocalizations l, HeaderDraft draft) => {
  'API_KEY': l.modelKey,
  for (final id in draft.slots.keys) id: '${l.providerHiddenValue} ${id.substring(7)}',
  ..._variables(l),
};

Future<void> _insert(
  BuildContext context,
  HeaderDraft draft,
  ProviderHeader h,
  VoidCallback changed, {
  TextRange? replace,
}) async {
  final l = context.l10n;
  final value = h.value;
  final text = value.text;
  final selection = replace ?? value.selection;
  final labels = _labels(l, draft);
  final result = await showTRDialog<String>(
    context: context,
    builder: (ctx) {
      Widget item(String id, String label, IconData icon) => TRNavigationRow(
        leading: Icon(icon),
        label: Text(label),
        disclosure: false,
        onPressed: () => Navigator.pop(ctx, id),
      );
      return TRDialog(
        title: Text(replace == null ? l.providerInsert : l.providerChangeToken),
        content: TRNavigationGroup(
          children: [
            item('API_KEY', l.modelKey, LucideIcons.keyRound),
            item('new', l.providerNewSecret, LucideIcons.plus),
            for (final id in draft.slots.keys) item(id, labels[id]!, LucideIcons.lockKeyhole),
            for (final e in _variables(l).entries) item(e.key, e.value, LucideIcons.braces),
            if (replace != null) item('remove', l.commonRemove, LucideIcons.trash2),
          ],
        ),
        actions: TRButton(
          appearance: AppAction.cancel,
          onPressed: () => Navigator.pop(ctx),
          child: Text(l.commonCancel),
        ),
      );
    },
  );
  if (result == null || !context.mounted || !draft.templates.contains(h)) return;
  var id = result;
  if (result == 'new') {
    final secret = await _secret(context);
    if (secret == null || !context.mounted || !draft.templates.contains(h)) return;
    var n = 1;
    final reserved = {...draft.slots.keys, ...draft.used};
    while (reserved.contains('SECRET_$n')) {
      n++;
    }
    draft.secrets.add(
      ProviderHeader()
        ..name.text = 'um-secret-$n'
        ..value.text = secret,
    );
    id = 'SECRET_$n';
  }
  final insert = id == 'remove' ? '' : _expression(id);
  final range = selection.isValid && selection.end <= text.length
      ? selection
      : TextRange.collapsed(text.length);
  value.value = TextEditingValue(
    text: text.replaceRange(range.start, range.end, insert),
    selection: TextSelection.collapsed(offset: range.start + insert.length),
  );
  changed();
}

List<Widget> providerHeaderRows(
  BuildContext context, {
  required HeaderDraft draft,
  required bool busy,
  required VoidCallback onChanged,
  required VoidCallback onSubmit,
  required Map<TextEditingController, String> errors,
}) {
  final l = context.l10n;
  final labels = _labels(l, draft);
  final tokens = {
    for (final e in labels.entries)
      for (final spelling in [_expression(e.key), '\$${e.key}']) spelling: e.value,
  };
  void changed() {
    draft.prune();
    onChanged();
  }

  return [
    for (final name in draft.legacy)
      TRNavigationRow(
        label: Text(name),
        description: Text(l.providerSavedSecret),
        leading: const Icon(LucideIcons.lockKeyhole),
        disclosure: false,
        trailing: TRIconButton(
          icon: const Icon(LucideIcons.trash2),
          label: l.providerRemoveHeader,
          appearance: AppAction.inlineRemoval,
          onPressed: busy
              ? null
              : () {
                  draft.removed.add(name);
                  changed();
                },
        ),
      ),
    for (final h in draft.templates) ...[
      TRTextField(
        key: h.nameKey,
        label: l.providerHeaderName,
        controller: h.name,
        onChanged: (_) => changed(),
        enabled: !busy,
        errorText: errors[h.name],
        reserveErrorSpace: true,
        onSubmitted: (_) => onSubmit(),
        trailingAction: TRFieldAction(
          label: l.providerRemoveHeader,
          icon: LucideIcons.trash2,
          onPressed: busy
              ? null
              : () {
                  draft.templates.remove(h);
                  h.dispose();
                  changed();
                },
        ),
      ),
      TRTemplateField(
        key: h.valueKey,
        label: l.mcpValue,
        controller: h.value,
        enabled: !busy,
        tokens: tokens,
        tokenPattern: _variable,
        secretTokens: {
          for (final key in tokens.keys)
            if (key.contains('SECRET_') || key.contains('API_KEY')) key,
        },
        onChanged: (_) => changed(),
        onSubmitted: (_) => onSubmit(),
        errorText: errors[h.value],
        helperText: l.providerTokenHint,
        onTokenTap: busy ? null : (_, range) => _insert(context, draft, h, changed, replace: range),
        trailingAction: TRFieldAction(
          label: l.providerInsert,
          icon: LucideIcons.plus,
          onPressed: busy ? null : () => _insert(context, draft, h, changed),
        ),
      ),
    ],
    TRNavigationRow(
      label: AppText.support(l.providerAddHeader),
      disclosure: false,
      enabled: !busy,
      trailing: const Icon(LucideIcons.plus),
      onPressed: busy
          ? null
          : () {
              draft.templates.add(ProviderHeader());
              changed();
            },
    ),
  ];
}
