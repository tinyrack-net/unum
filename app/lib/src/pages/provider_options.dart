import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'provider_headers.dart';

/// Public request settings are never part of the write-only credential set.
class ProviderOptions {
  ProviderOptions({
    required String protocol,
    required String auth,
    required String authHeader,
    required Map<String, String> headerTemplates,
    Map<String, dynamic> extraBody = const {},
  }) : initialProtocol = protocol,
       initialAuth = auth,
       initialHeader = authHeader,
       initialTemplates = headerTemplates,
       initialBody = _format(extraBody);

  static String _format(Map<String, dynamic> body) =>
      body.isEmpty ? '' : const JsonEncoder.withIndent('  ').convert(body);
  final String initialProtocol, initialAuth, initialHeader, initialBody;
  final Map<String, String> initialTemplates;
  final authFocus = FocusNode(), bodyFocus = FocusNode();
  void revealIssue() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      if (authError(currentMessages) != null) {
        authFocus.requestFocus();
      } else if (_firstHeaderError?.currentContext case final target?) {
        Scrollable.ensureVisible(target, alignment: .5);
      } else if (bodyFocus.context != null) {
        bodyFocus.requestFocus();
      }
    });
  }

  GlobalKey? _firstHeaderError;
  bool _disposed = false;
  Key headersKey = UniqueKey(), bodyKey = UniqueKey();
  bool headersOpen = false, bodyOpen = false;
  final removedHeaders = <String>{};
  bool get usesApiKey => templates.any((h) => headerVariables(h.value.text).contains('API_KEY'));
  HeaderDraft draft(List<ProviderHeader> secrets, List<String> kept) => HeaderDraft(
    templates: templates,
    secrets: secrets,
    kept: kept,
    removed: removedHeaders,
    authName: auth == 'bearer' ? 'authorization' : authHeader,
  );
  String? authError(AppLocalizations l) => auth != 'header'
      ? null
      : authHeader.isEmpty
      ? l.providerAuthHeaderRequired
      : !validHeaderName(authHeader) || authHeader == 'authorization'
      ? l.providerHeaderWrongName
      : null;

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
      authChanged ||
      removedHeaders.isNotEmpty ||
      protocol != initialProtocol ||
      !mapEquals(headerValues(templates), initialTemplates);
  bool get changed => lookupChanged || body.text != initialBody;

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

  /// Throws [ApiException] with a localized message for an invalid draft.
  CustomConnection connection({
    required String baseUrl,
    required String? apiKey,
    required List<ProviderHeader> headers,
    List<String> keptHeaders = const [],
  }) {
    final draftHeaders = draft(headers, keptHeaders);
    final issue = authError(currentMessages) ?? draftHeaders.errors(currentMessages).values.firstOrNull;
    if (issue != null) throw ApiException(400, issue);
    return CustomConnection(
      baseUrl: baseUrl,
      apiKey: auth == 'none' && !usesApiKey ? null : apiKey,
      headers: draftHeaders.changes,
      protocol: protocol,
      auth: auth,
      authHeader: authHeader,
      headerTemplates: headerValues(templates)!,
      extraBody: extraBody,
    );
  }

  void dispose() {
    header.dispose();
    body.dispose();
    _disposed = true;
    authFocus.dispose();
    bodyFocus.dispose();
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
  required bool showErrors,
  required VoidCallback onSubmit,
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
        TRSelectItem(value: 'none', label: l.providerManualAuth),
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
        focusNode: options.authFocus,
        enabled: !busy,
        placeholder: 'x-api-key',
        errorText: showErrors ? options.authError(l) : null,
        reserveErrorSpace: true,
        onSubmitted: (_) => onSubmit(),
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
  required List<String> keptHeaders,
  required bool showErrors,
  required VoidCallback onSubmit,
  required bool busy,
  required VoidCallback onChanged,
}) {
  final l = context.l10n;
  final draft = options.draft(headers, keptHeaders);
  final errors = showErrors ? draft.errors(l) : <TextEditingController, String>{};
  String? bodyError;
  if (showErrors) {
    try {
      options.extraBody;
    } on ApiException {
      bodyError = l.providerBodyInvalid;
    }
  }
  final firstError = errors.keys.firstOrNull;
  options._firstHeaderError = null;
  for (final h in draft.templates) {
    if (firstError == h.name) options._firstHeaderError = h.nameKey;
    if (firstError == h.value) options._firstHeaderError = h.valueKey;
  }
  // Preserve expansion when the last problem is fixed. Disclosure changes
  // are presentation state only, never edits to the connection draft.
  if (errors.isNotEmpty && !options.headersOpen) {
    options.headersOpen = true;
    options.headersKey = UniqueKey();
  }
  if (bodyError != null && !options.bodyOpen) {
    options.bodyOpen = true;
    options.bodyKey = UniqueKey();
  }
  return [
    TRDisclosureRow(
      label: Text(l.mcpHeader),
      key: options.headersKey,
      defaultOpen: options.headersOpen,
      onOpenChange: (open) => options.headersOpen = open,
      summary: providerSummary(context, options.templates.length + draft.legacy.length),
      content: TRDividedRows(
        children: providerHeaderRows(
          context,
          draft: draft,
          busy: busy,
          onChanged: onChanged,
          onSubmit: onSubmit,
          errors: errors,
        ),
      ),
    ),
    TRDisclosureRow(
      key: options.bodyKey,
      defaultOpen: options.bodyOpen,
      onOpenChange: (open) => options.bodyOpen = open,
      label: Text(l.providerBody),
      summary: bodyError != null
          ? AppText.warning(l.providerCheckJson)
          : options.body.text.trim().isEmpty
          ? Text(l.providerNone)
          : AppText.configured(l.providerConfigured),
      content: TRDividedRows(
        children: [
          TRTextField(
            key: const ValueKey('provider-extra-body'),
            label: l.scheduleJson,
            controller: options.body,
            focusNode: options.bodyFocus,
            enabled: !busy,
            errorText: bodyError,
            helperText: l.providerBodyHint,
            minLines: 2,
            maxLines: 6,
            placeholder: '{"temperature": 0.5}',
            onChanged: (_) => onChanged(),
          ),
        ],
      ),
    ),
  ];
}
