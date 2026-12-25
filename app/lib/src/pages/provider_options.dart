import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'provider_headers.dart';

/// Public request settings are never part of the write-only credential set.
class ProviderOptions {
  ProviderOptions(LlmPreset? preset, [LlmProviderView? saved])
    : initialProtocol = saved?.protocol ?? preset?.protocol ?? 'chat',
      initialAuth = saved?.auth ?? preset?.auth ?? 'bearer',
      initialHeader = saved?.authHeader ?? preset?.authHeader ?? '',
      initialTemplates = saved?.headerTemplates ?? preset?.headerTemplates ?? const {},
      initialBody = _format(saved?.extraBody ?? preset?.extraBody ?? const {});

  static String _format(Map<String, dynamic> body) =>
      body.isEmpty ? '' : const JsonEncoder.withIndent('  ').convert(body);
  final String initialProtocol, initialAuth, initialHeader, initialBody;
  final Map<String, String> initialTemplates;
  late String protocol = initialProtocol, auth = initialAuth;
  late final header = TextEditingController(text: initialHeader);
  late final body = TextEditingController(text: initialBody);
  late final templates = [
    for (final e in initialTemplates.entries)
      ProviderHeader()
        ..name.text = e.key
        ..value.text = e.value,
  ];
  String get authHeader => auth == 'header' ? header.text.trim().toLowerCase() : '';
  bool get authChanged => auth != initialAuth || authHeader != initialHeader;
  bool get lookupChanged =>
      authChanged || protocol != initialProtocol || !mapEquals(headerValues(templates), initialTemplates);

  Map<String, dynamic> get extraBody {
    if (body.text.trim().isEmpty) return {};
    try {
      final value = jsonDecode(body.text);
      if (value is Map<String, dynamic>) return value;
    } on FormatException {
      /* Report the same localized message for invalid JSON and non-objects. */
    }
    throw ApiException(400, currentMessages.providerBodyInvalid);
  }

  PutLlmProvider input({
    required String name,
    required String preset,
    required String baseUrl,
    required String model,
    required String? apiKey,
    required List<ProviderHeader> headers,
    bool keepCredentials = false,
    List<String> savedHeaders = const [],
    Map<String, int>? modelOverrides,
    Map<String, String>? modelEfforts,
  }) {
    final secrets = headerValues(headers);
    final values = headerValues(templates);
    if (auth == 'header' && authHeader.isEmpty) {
      throw ApiException(400, currentMessages.providerAuthHeaderRequired);
    }
    if (secrets == null ||
        values == null ||
        values.containsKey(authHeader) ||
        secrets.containsKey(authHeader) ||
        secrets.keys.any(values.containsKey) ||
        (keepCredentials && savedHeaders.any(values.containsKey))) {
      throw ApiException(400, currentMessages.providerHeaderInvalid);
    }
    return PutLlmProvider(
      name: name,
      preset: preset,
      baseUrl: baseUrl,
      model: model,
      apiKey: auth == 'none' ? null : apiKey,
      headers: secrets,
      protocol: protocol,
      auth: auth,
      authHeader: authHeader,
      headerTemplates: values,
      extraBody: extraBody,
      keepCredentials: keepCredentials,
      modelOverrides: modelOverrides,
      modelEfforts: modelEfforts,
    );
  }

  void dispose() {
    header.dispose();
    body.dispose();
    for (final h in templates) {
      h.dispose();
    }
  }
}

TRSelect<String> providerProtocolField(
  BuildContext context, {
  required ProviderOptions options,
  required bool busy,
  required VoidCallback onChanged,
}) {
  final l = context.l10n;
  return TRSelect<String>.controlled(
    inlineValue: true,
    presentation: TRSelectPresentation.adaptive(context),
    width: double.infinity,
    label: l.providerProtocol,
    value: options.protocol,
    enabled: !busy,
    items: [
      TRSelectItem(value: 'chat', label: 'OpenAI Chat Completions'),
      TRSelectItem(value: 'responses', label: 'OpenAI Responses'),
      TRSelectItem(value: 'messages', label: 'Anthropic Messages'),
      TRSelectItem(value: 'gemini', label: 'Gemini'),
    ],
    onValueChange: (v) {
      if (v == null || v == options.protocol) return;
      options.protocol = v;
      onChanged();
    },
  );
}

List<Widget> providerAuthFields(
  BuildContext context, {
  required ProviderOptions options,
  required bool busy,
  required VoidCallback onAuthChanged,
}) {
  final l = context.l10n;
  return [
    TRSelect<String>.controlled(
      inlineValue: true,
      presentation: TRSelectPresentation.adaptive(context),
      width: double.infinity,
      label: l.providerAuth,
      value: options.auth,
      enabled: !busy,
      items: [
        TRSelectItem(value: 'none', label: l.providerNone),
        TRSelectItem(value: 'bearer', label: 'Bearer'),
        TRSelectItem(value: 'header', label: l.providerHeaderAuth),
      ],
      onValueChange: (v) {
        if (v == null || v == options.auth) return;
        options.auth = v;
        onAuthChanged();
      },
    ),
    if (options.auth == 'header')
      TRTextField(
        key: const ValueKey('provider-auth-header'),
        label: l.providerAuthHeader,
        controller: options.header,
        enabled: !busy,
        placeholder: 'x-api-key',
        onChanged: (_) => onAuthChanged(),
      ),
  ];
}

Widget providerSummary(BuildContext context, int count, {String? fallback}) => count == 0
    ? Text(fallback ?? context.l10n.providerNone)
    : AppText.configured(context.l10n.providerItemCount(count));

List<Widget> providerRequestFields(
  BuildContext context, {
  required ProviderOptions options,
  required List<ProviderHeader> headers,
  int keptSecretCount = 0,
  required bool busy,
  required VoidCallback onChanged,
}) {
  final l = context.l10n;
  Widget bodySummary() {
    try {
      return options.extraBody.isEmpty ? Text(l.providerNone) : AppText.configured(l.providerConfigured);
    } on ApiException {
      return AppText.warning(l.providerCheckJson);
    }
  }

  return [
    TRDisclosureRow(
      label: Text(l.providerPublic),
      summary: providerSummary(context, options.templates.length),
      content: TRDividedRows(
        children: [
          AppText.warning(l.providerTemplateHint),
          if (options.templates.isNotEmpty)
            TRDisclosureButton(
              label: Text(l.providerVariables),
              content: AppText.selectableCode(r'$SESSION_ID, $REQUEST_ID, $MODEL_ID, $MESSAGE_ID, $RUN_ID'),
            ),
          ...providerHeaderRows(
            context,
            public: true,
            headers: options.templates,
            busy: busy,
            onChanged: onChanged,
          ),
        ],
      ),
    ),
    TRDisclosureRow(
      label: Text(l.providerSecret),
      summary: providerSummary(context, keptSecretCount + headers.length),
      content: TRDividedRows(
        children: providerHeaderRows(context, headers: headers, busy: busy, onChanged: onChanged),
      ),
    ),
    TRDisclosureRow(
      label: Text(l.providerBody),
      summary: bodySummary(),
      content: TRDividedRows(
        children: [
          TRTextField(
            key: const ValueKey('provider-extra-body'),
            label: l.scheduleJson,
            controller: options.body,
            enabled: !busy,
            minLines: 2,
            maxLines: 6,
            placeholder: '{"temperature": 0.5}',
            onChanged: (_) => onChanged(),
          ),
          AppText.support(l.providerBodyHint),
        ],
      ),
    ),
  ];
}

/// A command, not a picker or an independent button inside a field row.
TRNavigationRow modelLoadRow(
  BuildContext context, {
  required bool loading,
  required bool reload,
  required VoidCallback? onPressed,
}) {
  final l = context.l10n;
  return TRNavigationRow(
    disclosure: false,
    enabled: !loading && onPressed != null,
    label: Text(reload ? l.modelReload : l.modelLoad),
    trailing: loading ? TRSpinner(label: l.modelLoading) : const Icon(LucideIcons.refreshCw),
    onPressed: loading ? null : onPressed,
  );
}
