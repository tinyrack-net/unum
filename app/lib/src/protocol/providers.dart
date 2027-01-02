part of '../core_client.dart';

/// A model of one connection, shown and sent by its raw ID.
typedef ModelChoice = ({String provider, String model});

ModelChoice? _modelChoice(Map<String, dynamic>? j) =>
    j == null ? null : (provider: j['provider'] as String, model: j['model'] as String);

/// How a connection is set up, and the label it carries in lists.
enum ConnectionKind {
  account('account'),
  apiKey('api_key'),
  local('local'),
  custom('custom');

  const ConnectionKind(this.wire);
  final String wire;
  static ConnectionKind parse(Object? value) => values.firstWhere((k) => k.wire == value);
}

class LlmPreset {
  LlmPreset.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      kind = ConnectionKind.parse(j['kind']),
      protocol = j['protocol'] as String,
      auth = j['auth'] as String,
      authHeader = j['auth_header'] as String,
      headerTemplates = (j['header_templates'] as Map).cast<String, String>(),
      baseUrl = j['base_url'] as String;
  final ConnectionKind kind;
  final String protocol, auth, authHeader;
  final Map<String, String> headerTemplates;
  final String id, name, baseUrl;
}

class AutomaticWindow {
  AutomaticWindow.fromJson(Map<String, dynamic> j)
    : window = j['window'] as int,
      windowSource = WindowSource.values.asNameMap()[j['window_source']] ?? WindowSource.fallback;
  final int window;
  final WindowSource windowSource;
}

/// What one model accepts. [efforts] is null when support is unknown and
/// empty when the model has no thinking levels.
class ModelOptions {
  const ModelOptions({
    this.efforts,
    this.defaultEffort,
    this.automaticWindow,
    this.automaticInput,
    this.automaticOutput,
  });
  ModelOptions.fromJson(Map<String, dynamic> j)
    : automaticInput = j['automatic_input'] as int?,
      automaticOutput = j['automatic_output'] as int?,
      automaticWindow = j['automatic_window'] == null
          ? null
          : AutomaticWindow.fromJson(j['automatic_window'] as Map<String, dynamic>),
      efforts = (j['efforts'] as List?)?.cast<String>(),
      defaultEffort = j['default_effort'] as String?;
  final List<String>? efforts;
  final String? defaultEffort;
  final int? automaticInput, automaticOutput;
  final AutomaticWindow? automaticWindow;
}

/// Transport fields are the effective values, resolved by the server.
class LlmProviderView {
  LlmProviderView.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      kind = ConnectionKind.parse(j['kind']),
      preset = j['preset'] as String?,
      codexVersion = j['codex_version'] as String?,
      codexDefaultVersion = j['codex_default_version'] as String?,
      protocol = j['protocol'] as String,
      auth = j['auth'] as String,
      authHeader = j['auth_header'] as String,
      headerTemplates = (j['header_templates'] as Map).cast<String, String>(),
      extraBody = j['extra_body'] as Map<String, dynamic>,
      baseUrl = j['base_url'] as String,
      keySource = j['key_source'] as String,
      headerNames = (j['header_names'] as List).cast<String>(),
      modelInputOverrides =
          (j['model_input_overrides'] as Map<String, dynamic>?)?.cast<String, int>() ?? const {},
      modelOutputOverrides =
          (j['model_output_overrides'] as Map<String, dynamic>?)?.cast<String, int>() ?? const {},
      automaticInputs = (j['automatic_inputs'] as Map<String, dynamic>?)?.cast<String, int>() ?? const {},
      automaticOutputs = (j['automatic_outputs'] as Map<String, dynamic>?)?.cast<String, int>() ?? const {},
      modelOverrides = (j['model_overrides'] as Map<String, dynamic>).map(
        (id, value) => MapEntry(id, value['context_window'] as int),
      ),
      modelEfforts = (j['model_efforts'] as Map<String, dynamic>).cast<String, String>(),
      automaticWindows = (j['automatic_windows'] as Map<String, dynamic>).map(
        (id, value) => MapEntry(id, AutomaticWindow.fromJson(value as Map<String, dynamic>)),
      );
  final ConnectionKind kind;

  /// The preset, or the vendor of an account. Null for custom connections.
  final String? preset;

  /// A null override follows the server default. No default means unsupported.
  final String? codexVersion, codexDefaultVersion;
  final String protocol, auth, authHeader;
  final Map<String, String> headerTemplates;
  final Map<String, dynamic> extraBody;
  final Map<String, int> modelInputOverrides;
  final Map<String, int> modelOutputOverrides;
  final Map<String, int> automaticInputs;
  final Map<String, int> automaticOutputs;
  final Map<String, int> modelOverrides;
  final Map<String, String> modelEfforts;
  final Map<String, AutomaticWindow> automaticWindows;
  final String id, name, baseUrl, keySource;
  final List<String> headerNames;
}

class LlmProviders {
  LlmProviders.fromJson(Map<String, dynamic> j)
    : defaultModel = _modelChoice(j['default_model'] as Map<String, dynamic>?),
      presets = (j['presets'] as List).map((e) => LlmPreset.fromJson(e as Map<String, dynamic>)).toList(),
      providers = (j['providers'] as List)
          .map((e) => LlmProviderView.fromJson(e as Map<String, dynamic>))
          .toList();

  /// Connections can exist before a default model is chosen.
  final ModelChoice? defaultModel;
  final List<LlmPreset> presets;
  final List<LlmProviderView> providers;
}

/// What to connect to. Holds write-only secrets: build it for one request and
/// never store, log or describe it.
sealed class LlmConnection {
  const LlmConnection();
  Map<String, dynamic> toJson();
}

final class PresetConnection extends LlmConnection {
  const PresetConnection(this.preset, {this.baseUrl, this.apiKey});
  final String preset;

  /// Only local presets have an editable address.
  final String? baseUrl;
  final String? apiKey;
  @override
  Map<String, dynamic> toJson() => {
    'kind': 'preset',
    'preset': preset,
    'base_url': ?baseUrl,
    'api_key': ?apiKey,
  };
}

final class AccountConnection extends LlmConnection {
  const AccountConnection(this.vendor, this.callback);
  final String vendor, callback;
  @override
  Map<String, dynamic> toJson() => {'kind': 'account', 'vendor': vendor, 'callback': callback};
}

final class CustomConnection extends LlmConnection {
  const CustomConnection({
    required this.baseUrl,
    required this.protocol,
    required this.auth,
    required this.authHeader,
    required this.headerTemplates,
    required this.extraBody,
    required this.headers,
    this.apiKey,
  });
  final String baseUrl, protocol, auth, authHeader;
  final Map<String, String> headerTemplates, headers;
  final Map<String, dynamic> extraBody;
  final String? apiKey;
  @override
  Map<String, dynamic> toJson() => {
    'kind': 'custom',
    'base_url': baseUrl,
    'protocol': protocol,
    'auth': auth,
    'auth_header': authHeader,
    'header_templates': headerTemplates,
    'extra_body': extraBody,
    'api_key': ?apiKey,
    'headers': headers,
  };
}

/// The endpoint and key from the server environment. First-run setup only.
final class ServerConnection extends LlmConnection {
  const ServerConnection();
  @override
  Map<String, dynamic> toJson() => {'kind': 'server'};
}

/// Asks an existing draft for its models again, without a new sign-in.
final class DraftConnection extends LlmConnection {
  const DraftConnection(this.draftId);
  final String draftId;
  @override
  Map<String, dynamic> toJson() => {'kind': 'draft', 'draft_id': draftId};
}

/// A verified connection waiting to be saved. Single use, short-lived.
class ConnectionDraft {
  ConnectionDraft.fromJson(Map<String, dynamic> j)
    : id = j['draft_id'] as String,
      models = {...(j['models'] as List).cast<String>()}.toList(),
      listing = switch (j['listing']) {
        'ok' => ModelListing.ok,
        'unreachable' => ModelListing.unreachable,
        _ => ModelListing.unsupported,
      };
  final String id;
  final List<String> models;

  final ModelListing listing;
}

/// After an account signs in, a temporarily [unreachable] list can be retried
/// with the same draft. [unsupported] means there is no list to ask for.
enum ModelListing { ok, unsupported, unreachable }
