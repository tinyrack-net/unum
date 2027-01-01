import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart' show DeepCollectionEquality;

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'closing_socket_io.dart' if (dart.library.js_interop) 'closing_socket_web.dart';
import 'connect/invite.dart';
import 'connect/management.dart';
import 'connect/read_client.dart';

export 'connect/invite.dart' show ConnectInvite;
export 'connect/management.dart';
export 'connect/push_event.dart';

part 'connect/admin.dart';
part 'connect/broker.dart';

/// A completely local backend must supply both transports together.
abstract interface class LocalBackend {
  http.Client get client;
  ChatConnection chat(CoreConfig config, void Function()? onReceive);
}

/// A server address plus, once signed in, a session token.
class CoreConfig {
  const CoreConfig({required this.baseUrl, this.token, this.backend, this.chatObserver})
    : connectClient = null;

  /// In-memory only. The authenticated transport owner supplies and closes the
  /// client. This reserved origin is only a request key, never a dial target.
  static final connectOrigin = Uri.parse('https://connect.invalid');
  CoreConfig.connect(ConnectReadClient client, {this.chatObserver})
    : connectClient = client,
      baseUrl = connectOrigin.origin,
      token = null,
      backend = null;

  final ConnectReadClient? connectClient;
  final ChatObserver? chatObserver;
  final LocalBackend? backend;

  /// e.g. `http://127.0.0.1:7000`
  final String baseUrl;
  final String? token;

  CoreConfig withToken(String? token) {
    if (connectClient != null) throw StateError('Connect does not use direct sessions');
    return CoreConfig(baseUrl: baseUrl, token: token, backend: backend);
  }

  Uri http(String path) {
    if (connectClient == null) return Uri.parse('${normalize(baseUrl)}$path');
    // Reject traversal before Uri can normalize an unsupported route into a
    // permitted one. Query values are added separately via Uri.replace.
    final uri = Uri.parse('$connectOrigin$path');
    if (!path.startsWith('/api/') || uri.path != path || uri.hasQuery || uri.hasFragment) {
      throw StateError('Invalid Connect path');
    }
    return uri;
  }

  Uri ws(String path) {
    if (connectClient != null) throw StateError('Connect cannot open direct sockets');
    if (backend != null) throw StateError('Local sessions cannot open sockets');
    final base = Uri.parse(normalize(baseUrl));
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}$path',
      queryParameters: {'token': ?token},
    );
  }

  Uri activityStream() {
    final uri = ws('/api/events');
    return uri.replace(queryParameters: {...uri.queryParameters, 'sparse': 'true'});
  }

  /// Adds a scheme when missing and strips trailing slashes.
  static String normalize(String url) {
    var s = url.trim();
    if (!s.contains('://')) s = 'http://$s';
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }
}

class ApiException implements Exception {
  const ApiException(this.status, this.message, {this.expired = false, this.code});
  final bool expired;

  /// Stable reason from the server. A coded failure concerns the request (for
  /// example a model provider refusing a key), never this session or server.
  final String? code;
  bool get connectionFailure =>
      code == null && (status == 0 || status == 408 || status >= 500 || unauthorized);
  final int status;
  final String message;

  bool get unauthorized => status == 401 && code == null;

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Models (mirror crates/proto/src/client.rs and hub.rs)

class LlmDefaults {
  LlmDefaults.fromJson(Map<String, dynamic> j)
    : baseUrl = j['base_url'] as String,
      model = j['model'] as String,
      hasKey = j['has_key'] as bool,
      presets = (j['presets'] as List).map((e) => LlmPreset.fromJson(e as Map<String, dynamic>)).toList();
  final List<LlmPreset> presets;

  final String baseUrl;
  final String model;
  final bool hasKey;
}

class ServerStatus {
  ServerStatus.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      version = j['version'] as String,
      configured = j['configured'] as bool,
      setupConnectOrigin = j['setup_connect_origin'] as String?,
      setupMobileSupported = j['setup_mobile_supported'] == true,
      authMode = j['auth']['mode'] as String,
      oidcName = j['auth']['display_name'] as String?,
      llmDefaults = LlmDefaults.fromJson(j['llm_defaults'] as Map<String, dynamic>);

  final String name;
  final String version;
  ServerStatus.afterSetup(ServerStatus original)
    : configured = true,
      setupConnectOrigin = null,
      setupMobileSupported = false,
      name = original.name,
      version = original.version,
      authMode = original.authMode,
      oidcName = original.oidcName,
      llmDefaults = original.llmDefaults;
  final String? setupConnectOrigin;
  final bool setupMobileSupported;
  final bool configured;
  final String authMode;
  final String? oidcName;
  bool get oidcOnly => authMode == 'oidc';
  bool get oidcSetup => !configured && authMode != 'password';
  final LlmDefaults llmDefaults;
}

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

/// Dedicated capsule captures on /devices/ws, not agent-facing device tools.
abstract final class DeviceCaptureWire {
  static const start = 'capture_start';
  static const reply = 'capture_reply';
  static Map<String, Object> available(bool enabled) => {'type': 'capture_available', 'enabled': enabled};
  static Map<String, String> request(String id, String packet) => {
    'type': 'capture_request',
    'id': id,
    'packet': packet,
  };
  static Map<String, Object> result(String id, {String jpeg = '', Map<String, dynamic> info = const {}}) => {
    'type': 'capture_result',
    'id': id,
    'ok': jpeg.isNotEmpty,
    'jpeg': jpeg,
    'info': jpeg.isEmpty ? const <String, dynamic>{} : info,
  };
}

/// Update messages on /devices/ws (proto::device).
abstract final class DeviceUpdateWire {
  static Map<String, String?> updateHost(String? name) => {'type': 'update_host', 'environment': name};
  static const requestUpdate = 'request_update';
  static Map<String, String> updateState(String state) => {'type': 'update_state', 'update_state': state};
}

class OnlineDevice {
  OnlineDevice.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      session = j['session'] as String,
      name = j['name'] as String,
      appVersion = j['app_version'] as String? ?? '',
      updateHost = j['update_host'] as String?,
      updateState = j['update_state'] as String?;
  final String? updateHost;

  final String id;
  final String session;
  final String name;
  final String appVersion;
  final String? updateState;
}

typedef ResourceSetting = ({String key, int value, int defaultValue, int min, int max, String unit});
typedef ResourceLimit = ({String key, String group, String kind, String value, String reason});
typedef ResourceEvent = ({String id, String code, DateTime at, int? actual, int? limit, String? unit});

class AdminResources {
  AdminResources.fromJson(Map<String, dynamic> json)
    : revision = json['revision'] as int,
      settings = [
        for (final row in (json['settings'] as List).cast<Map<String, dynamic>>())
          (
            key: row['key'] as String,
            value: row['value'] as int,
            defaultValue: row['defaultValue'] as int,
            min: row['min'] as int,
            max: row['max'] as int,
            unit: row['unit'] as String,
          ),
      ],
      catalog = [
        for (final row in (json['catalog'] as List? ?? const []).cast<Map<String, dynamic>>())
          (
            key: row['key'] as String,
            group: row['group'] as String,
            kind: row['kind'] as String,
            value: row['value'] as String,
            reason: row['reason'] as String,
          ),
      ],
      recent = [
        for (final row in (json['recent'] as List).cast<Map<String, dynamic>>())
          (
            id: row['id'] as String,
            code: row['code'] as String,
            at: DateTime.fromMillisecondsSinceEpoch(row['at'] as int),
            actual: row['actual'] as int?,
            limit: row['limit'] as int?,
            unit: row['unit'] as String?,
          ),
      ];
  final int revision;
  final List<ResourceSetting> settings;
  final List<ResourceLimit> catalog;
  final List<ResourceEvent> recent;
}

enum AccountRole { admin, user }

enum AccountStatus { active, disabled }

class AccountInfo {
  AccountInfo.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      email = json['email'] as String,
      displayName = json['display_name'] as String,
      hasPassword = json['has_password'] == true,
      hasOidc = json['has_oidc'] == true,
      role = AccountRole.values.byName(json['role'] as String),
      status = AccountStatus.values.byName(json['status'] as String);
  final String id, email, displayName;
  final bool hasPassword, hasOidc;
  final AccountRole role;
  final AccountStatus status;
}

class SessionInfo {
  SessionInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      createdAt = DateTime.fromMillisecondsSinceEpoch((j['created_at'] as int) * 1000),
      lastSeen = DateTime.fromMillisecondsSinceEpoch((j['last_seen'] as int) * 1000),
      authMethod = j['auth_method'] as String? ?? 'password',
      current = j['current'] as bool;

  final String id;
  final String name;
  final DateTime createdAt;
  final DateTime lastSeen;
  final bool current;
  final String authMethod;
}

class WslOrigin {
  const WslOrigin(this.parentEnv, this.distribution, this.version);
  WslOrigin.fromJson(Map<String, dynamic> j)
    : this(j['parent_env'] as String, j['distribution'] as String, j['version'] as int);
  final String parentEnv;
  final String distribution;
  final int version;
  Map<String, dynamic> toJson() => {
    'parent_env': parentEnv,
    'distribution': distribution,
    'version': version,
  };
}

/// Mirrors `unum_proto::envd::LocalServer`.
class LocalMcpServer {
  LocalMcpServer.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      transport = j['transport'] as String? ?? 'stdio',
      state = j['state'] as String,
      tools = j['tools'] as int? ?? 0,
      error = j['error'] as String?,
      toolNames = (j['tool_names'] as List?)?.cast<String>();
  final String name;

  /// Tools found while the server is off. Null when it was not checked.
  final List<String>? toolNames;

  /// `stdio` or `http`.
  final String transport;

  /// `ready`, `off`, `error` or `unchecked`.
  final String state;
  final int tools;
  final String? error;
}

/// Mirrors `unum_proto::envd::LocalMcpConfig`: launch settings with their states.
class LocalMcpConfig {
  LocalMcpConfig.fromJson(Map<String, dynamic> j)
    : servers = Map<String, dynamic>.from(j['servers'] as Map),
      status = [for (final s in j['status'] as List) LocalMcpServer.fromJson(s as Map<String, dynamic>)],
      supportsDisabledSave = j['supports_disabled_save'] == true,
      writable = j['writable'] as bool,
      path = j['path'] as String?;

  /// `mcpServers` entries.
  final Map<String, dynamic> servers;
  final List<LocalMcpServer> status;
  final bool writable, supportsDisabledSave;
  final String? path;
}

class EnvInfo {
  final Map<String, List<String>> mcpTools;

  /// Last reported local MCP servers, also while offline.
  final List<LocalMcpServer> mcpServers;

  /// The connected envd accepts MCP settings changes.
  final bool mcpConfig;
  final WslOrigin? wsl;
  final String? home;
  final bool createDir;
  final bool enabled;
  final String displayName;
  final String description;
  EnvInfo.fromJson(Map<String, dynamic> j)
    : mcpTools = (j['mcp_tools'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, (v as List).cast<String>()),
      ),
      mcpServers = [
        for (final s in j['mcp_servers'] as List? ?? const [])
          LocalMcpServer.fromJson(s as Map<String, dynamic>),
      ],
      mcpConfig = j['mcp_config'] == true,
      wsl = j['wsl'] == null ? null : WslOrigin.fromJson(j['wsl'] as Map<String, dynamic>),
      displayName = (j['display_name'] ?? j['name']) as String,
      description = j['description'] as String? ?? '',
      home = j['home'] as String?,
      createDir = j['create_dir'] == true,
      enabled = j['enabled'] as bool? ?? true,
      name = j['name'] as String,
      state = j['state'] as String,
      hostname = j['hostname'] as String?,
      os = j['os'] as String?;

  final String name;
  final String? os;

  /// `connected` or `disconnected`, based on the current envd connection.
  final String state;
  final String? hostname;
}

class CreatedEnv {
  const CreatedEnv(this.env, this.pairingToken);
  final EnvInfo env;
  final String pairingToken;
}

List<String> _origins(Map<String, dynamic> json) {
  final values = json['origins'];
  if (values is! List || values.any((value) => value is! String)) {
    throw const FormatException('Expected origins to be an array of strings');
  }
  return values.cast<String>();
}

// Ranking is a convenience, never a grant. Keep exact origin matches ahead of
// other compatible accounts; never pick one on behalf of the owner.
List<SecretInfo> vaultChoices(
  Iterable<SecretInfo> secrets, {
  String? kind,
  List<String> origins = const [],
  List<String> fields = const [],
}) {
  final choices = secrets
      .where((s) => (kind == null || s.kind == kind) && fields.every(s.fields.contains))
      .toList();
  int score(SecretInfo s) {
    final index = s.origins.indexWhere(origins.contains);
    return index < 0 ? -0x7fffffff : -index;
  }

  return choices..sort((a, b) {
    var order = score(b).compareTo(score(a));
    if (order == 0) {
      order = (b.lastUsedAt?.millisecondsSinceEpoch ?? -1).compareTo(
        a.lastUsedAt?.millisecondsSinceEpoch ?? -1,
      );
    }
    if (order == 0) order = b.updatedAt.compareTo(a.updatedAt);
    if (order == 0) order = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return order == 0 ? a.id.compareTo(b.id) : order;
  });
}

/// Metadata of a vault secret. Never holds a value.
class SecretInfo {
  SecretInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      kind = j['kind'] as String,
      name = j['name'] as String,
      origins = _origins(j),
      fields = (j['fields'] as List).cast<String>(),
      createdAt = DateTime.fromMillisecondsSinceEpoch(((j['created_at'] ?? j['updated_at']) as int) * 1000),
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
      lastUsedAt = j['last_used_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((j['last_used_at'] as int) * 1000);

  final String id;

  /// `login`, `api_token` or `o_auth`.
  final String kind;
  final String name;
  final List<String> origins;
  String get targets => origins.isEmpty ? name : origins.join(', ');
  final List<String> fields;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? lastUsedAt;
}

class SecretUsage {
  const SecretUsage(this.kind, this.name);
  final String kind;
  final String name;
}

/// Mirrors `proto::skills`.
class SkillSummary {
  SkillSummary.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      description = j['description'] as String,
      enabled = j['enabled'] as bool,
      source = j['source'] as String,
      revision = j['revision'] as String?,
      files = [
        for (final f in j['files'] as List) f is String ? f : (f as Map<String, dynamic>)['path'] as String,
      ],
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000);

  final String id;
  final String name;
  final String description;
  final bool enabled;

  /// `user`, `agent` or immutable `system`.
  final String source;
  final List<String> files;
  final String? revision;
  final DateTime updatedAt;
}

class SkillFileData {
  SkillFileData({required this.path, required this.content});
  SkillFileData.fromJson(Map<String, dynamic> j)
    : path = j['path'] as String,
      content = j['content'] as String;
  String path;
  String content;
  Map<String, Object?> toJson() => {'path': path, 'content': content};
}

class SkillDetail {
  SkillDetail.fromJson(Map<String, dynamic> j)
    : summary = SkillSummary.fromJson(j),
      metadata = j['metadata'] as String? ?? '',
      body = j['body'] as String,
      directories = List<String>.from(j['directories'] as List? ?? const []),
      files = [for (final f in j['files'] as List) SkillFileData.fromJson(f as Map<String, dynamic>)];

  final SkillSummary summary;
  final String metadata;
  final String body;
  final List<SkillFileData> files;
  final List<String> directories;
}

/// Mirrors `proto::mcp::McpServer`.
class McpServerInfo {
  McpServerInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      title = j['title'] as String,
      url = j['url'] as String,
      auth = j['auth'] as String,
      enabled = j['enabled'] as bool,
      source = j['source'] as String,
      status = j['status'] as String,
      connection = j['connection'] as String? ?? j['status'] as String,
      tools = [for (final t in j['tools'] as List) McpToolInfo.fromJson(t as Map<String, dynamic>)],
      lastError = j['last_error'] as String?;

  final String id;
  final String name;
  final String title;
  final String url;

  /// `none`, `token` or `oauth`.
  final String auth;
  final bool enabled;
  final String source;

  /// `connected`, `needs_auth`, `error` or `disabled`.
  final String status;

  /// The last connection result, also for a service that is off.
  final String connection;
  final List<McpToolInfo> tools;
  final String? lastError;
}

class McpToolInfo {
  McpToolInfo.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      description = j['description'] as String? ?? '',
      readOnly = j['read_only'] as bool? ?? false;
  final String name;
  final String description;
  final bool readOnly;
}

class ToolPolicy {
  ToolPolicy({required this.rules, required this.mode, this.revision = 0});
  ToolPolicy.fromJson(Map<String, dynamic> j)
    : rules = Map<String, String>.from(j['rules'] as Map),
      mode = j['mode'] as String,
      revision = j['revision'] as int;
  final Map<String, String> rules;
  final String mode;
  final int revision;
  ToolPolicy change({String? mode, Map<String, String>? rules}) =>
      ToolPolicy(mode: mode ?? this.mode, rules: rules ?? this.rules, revision: revision);
  Map<String, Object?> toJson() => {'rules': rules, 'mode': mode, 'revision': revision};
}

/// Tools that follow another tool's exact rule until they have their own, as on
/// the server.
const extendedPermissions = {
  'agent_read': 'instructions_read',
  'browser_dialog': 'browser_click',
  'browser_blockers': 'browser_snapshot',
  'browser_resolve': 'browser_click',
  'browser_select': 'browser_click',
  'browser_wait': 'browser_snapshot',
};

/// Preview the same layer as the editor, excluding the exact rule being edited.
/// Only an absent result falls through to the global catalog decision.
String? inheritedToolRule(Map<String, String> rules, String key, {String? advertised}) {
  String? pattern(String name) {
    String? best;
    for (final k in rules.keys) {
      if (k == key || k.length <= (best?.length ?? 1) || !k.endsWith('*')) continue;
      if (name.startsWith(k.substring(0, k.length - 1))) best = k;
    }
    return rules[best];
  }

  final base = extendedPermissions[key];
  if (base != null &&
      !rules.keys.any((k) {
        if (!k.endsWith('*')) return false;
        final prefix = k.substring(0, k.length - 1);
        return key.startsWith(prefix) && !base.startsWith(prefix);
      })) {
    return rules[base] ?? pattern(base) ?? rules['*'];
  }
  final specific = pattern(key);
  if (specific != null) return specific;
  if (advertised != null) {
    // Legacy agent profiles used the bare service key or advertised tool name.
    return rules[key.substring(0, key.lastIndexOf(':'))] ??
        rules[advertised] ??
        pattern(advertised) ??
        rules['*'];
  }
  return key == 'tool_search' || key == 'tool_execute' ? null : rules['*'];
}

/// One entry of the server's permission catalog. [key] is the exact rule key,
/// [group] its wildcard and [global] the decision of the saved global policy.
class PolicyTool {
  PolicyTool.fromJson(Map<String, dynamic> j)
    : key = j['key'] as String,
      group = j['group'] as String,
      description = j['description'] as String? ?? '',
      readOnly = j['read_only'] as bool? ?? false,
      global = j['global'] as String;
  final String key, group, description, global;
  final bool readOnly;
}

/// The rule key of one service tool; [prefix] is `service:<id>:`.
String serviceToolKey(String prefix, String name) =>
    '$prefix${utf8.encode(name).map((v) => v.toRadixString(16).padLeft(2, '0')).join()}';

enum ApprovalScope { once, chat, service, tool, capsule }

// ---------------------------------------------------------------------------
// REST client

class AgentProfile {
  const AgentProfile({
    required this.id,
    required this.name,
    this.description = '',
    this.instructions = '',
    this.model,
    this.allowSubagent = false,
    this.permissions = const {},
    this.agentEdit = false,
    this.enabled = true,
    this.inheritInstructions,
  });
  static const limit = 16000;
  final String id, name, description, instructions;
  final ModelSelection? model;
  final bool allowSubagent, agentEdit, enabled;

  /// Null when the server predates global instructions, which rejects the field.
  final bool? inheritInstructions;
  final Map<String, String> permissions;

  AgentProfile.fromJson(Map j)
    : id = j['id'] as String,
      name = j['name'] as String,
      description = j['description'] as String,
      instructions = j['instructions'] as String,
      model = j['model'] == null
          ? null
          : ModelSelection(
              j['model']['provider'] as String,
              j['model']['model'] as String,
              effort: j['model']['effort'] as String?,
            ),
      allowSubagent = j['allow_subagent'] as bool,
      permissions = Map<String, String>.from(j['permissions'] as Map),
      agentEdit = j['agent_edit'] as bool? ?? false,
      inheritInstructions = j['inherit_instructions'] as bool?,
      enabled = j['enabled'] as bool;

  AgentProfile withPermissions(Map<String, String> permissions) => AgentProfile(
    id: id,
    name: name,
    description: description,
    instructions: instructions,
    model: model,
    allowSubagent: allowSubagent,
    permissions: permissions,
    agentEdit: agentEdit,
    enabled: enabled,
    inheritInstructions: inheritInstructions,
  );

  Map<String, dynamic> toJson() => {
    'id': id, 'name': name, 'description': description, 'instructions': instructions,
    // Profile pins are not conversation routes.
    'model': model == null
        ? null
        : {'provider': model!.provider, 'model': model!.model, 'effort': ?model!.effort},
    'allow_subagent': allowSubagent, 'permissions': permissions, 'agent_edit': agentEdit, 'enabled': enabled,
    'inherit_instructions': ?inheritInstructions,
  };
}

enum QueueMode {
  all('all'),
  oneAtATime('one-at-a-time');

  const QueueMode(this.wire);
  final String wire;
  static QueueMode parse(String value) => values.singleWhere((mode) => mode.wire == value);
}

enum SendMode {
  steer('steer'),
  followUp('follow-up'),
  interrupt('interrupt');

  const SendMode(this.wire);
  final String wire;
}

enum ChatSetting { defaultSendMode, steeringMode, followUpMode }

class ChatSettings {
  ChatSettings.fromJson(Map json)
    : defaultSendMode = SendMode.values.singleWhere((mode) => mode.wire == json['defaultSendMode']),
      steeringMode = QueueMode.parse(json['steeringMode']),
      followUpMode = QueueMode.parse(json['followUpMode']);
  final SendMode defaultSendMode;
  final QueueMode steeringMode, followUpMode;
}

/// The text shared by every agent that inherits.
class GlobalInstructions {
  const GlobalInstructions({this.content = '', this.agentEdit = false});
  GlobalInstructions.fromJson(Map j)
    : content = j['content'] as String,
      agentEdit = j['agent_edit'] as bool? ?? false;
  final String content;
  final bool agentEdit;

  /// The global text has no switch; the server always keeps it on.
  Map<String, dynamic> toJson() => {'enabled': true, 'content': content, 'agent_edit': agentEdit};
}

class AgentPreview {
  AgentPreview.fromJson(Map<String, dynamic> j)
    : prompt = j['prompt'] as String,
      blocks = [for (final b in j['blocks'] as List) AgentPreviewBlock.fromJson(b as Map)],
      tools = [for (final t in j['tools'] as List) AgentPreviewTool.fromJson(t as Map)],
      skills = [for (final s in j['skills'] as List) AgentPreviewSkill.fromJson(s as Map)],
      bindings = List<String>.from(j['bindings'] as List),
      excluded = [for (final e in j['excluded'] as List) AgentPreviewExcluded.fromJson(e as Map)],
      tokens = j['tokens'] as int?;
  final String prompt;
  final List<AgentPreviewBlock> blocks;
  final List<AgentPreviewTool> tools;
  final List<AgentPreviewSkill> skills;
  final List<String> bindings;
  final List<AgentPreviewExcluded> excluded;
  final int? tokens;
}

class AgentPreviewBlock {
  AgentPreviewBlock.fromJson(Map j) : id = j['id'] as String, text = j['text'] as String;
  final String id, text;
}

class AgentPreviewTool {
  AgentPreviewTool.fromJson(Map j)
    : name = j['name'] as String,
      description = j['description'] as String,
      parameters = j['parameters'] as Map<String, dynamic>,
      direct = j['direct'] as bool,
      code = j['code'] as bool;
  final String name, description;
  final Map<String, dynamic> parameters;
  final bool direct, code;
}

class AgentPreviewSkill {
  AgentPreviewSkill.fromJson(Map j)
    : name = j['name'] as String,
      description = j['description'] as String,
      body = j['body'] as String,
      source = j['source'] as String;
  final String name, description, body, source;
}

class AgentPreviewExcluded {
  AgentPreviewExcluded.fromJson(Map j) : name = j['name'] as String, reason = j['reason'] as String;
  final String name, reason;
}

class AgentProfiles {
  const AgentProfiles({
    required this.revision,
    required this.defaultId,
    required this.agents,
    this.globalInstructions,
  });
  AgentProfiles.fromJson(Map j)
    : revision = j['revision'] as int,
      defaultId = j['default_id'] as String,
      globalInstructions = j['global_instructions'] == null
          ? null
          : GlobalInstructions.fromJson(j['global_instructions'] as Map),
      agents = [for (final a in j['agents'] as List) AgentProfile.fromJson(a as Map)];
  final int revision;
  final String defaultId;
  final List<AgentProfile> agents;

  /// Null when the server predates global instructions, which rejects the field.
  final GlobalInstructions? globalInstructions;

  AgentProfiles change({
    String? defaultId,
    List<AgentProfile>? agents,
    GlobalInstructions? globalInstructions,
  }) => AgentProfiles(
    revision: revision,
    defaultId: defaultId ?? this.defaultId,
    agents: agents ?? this.agents,
    globalInstructions: globalInstructions ?? this.globalInstructions,
  );

  Map<String, dynamic> toJson() => {
    'revision': revision,
    'default_id': defaultId,
    'global_instructions': ?globalInstructions?.toJson(),
    'agents': [for (final a in agents) a.toJson()],
  };
}

/// One text Unum inserts into the system prompt of every agent. The server owns
/// built-in blocks and their defaults; newer servers may add ids and kinds.
class PromptBlock {
  const PromptBlock({
    required this.id,
    required this.kind,
    this.name,
    this.enabled = true,
    this.content = '',
    this.defaultContent,
    this.defaultChanged = false,
    this.variables = const [],
  });
  static const contentLimit = 32768, nameLimit = 128, customLimit = 64;

  PromptBlock.fromJson(Map j)
    : id = j['id'] as String,
      kind = j['kind'] as String,
      name = j['name'] as String?,
      enabled = j['enabled'] as bool,
      content = j['content'] as String,
      defaultContent = j['default_content'] as String?,
      defaultChanged = j['default_changed'] as bool? ?? false,
      variables = List<String>.from(j['variables'] as List? ?? const []);

  final String id, kind, content;
  final String? name, defaultContent;
  final bool enabled, defaultChanged;
  final List<String> variables;

  bool get custom => kind == 'custom';
  bool get edited => !custom && content != defaultContent;

  PromptBlock change({String? name, bool? enabled, String? content}) => PromptBlock(
    id: id,
    kind: kind,
    name: name ?? this.name,
    enabled: enabled ?? this.enabled,
    content: content ?? this.content,
    defaultContent: defaultContent,
    defaultChanged: defaultChanged,
    variables: variables,
  );

  PromptBlock get restored => custom ? this : change(enabled: true, content: defaultContent);

  /// Null keeps following the built-in default as it changes between releases.
  Map<String, dynamic> toJson() => {
    'id': id,
    'enabled': enabled,
    'name': custom ? name : null,
    'content': custom || edited ? content : null,
  };
}

/// A text Unum sends in one situation. Read-only: a PUT never contains it.
class PromptReference {
  PromptReference.fromJson(Map j) : id = j['id'] as String, content = j['content'] as String;
  final String id, content;
}

class PromptReferenceGroup {
  PromptReferenceGroup.fromJson(Map j)
    : id = j['id'] as String,
      prompts = [for (final p in j['prompts'] as List) PromptReference.fromJson(p as Map)];
  final String id;
  final List<PromptReference> prompts;
}

/// Array order is insertion order for blocks and display order for references.
class PromptBlocks {
  const PromptBlocks({required this.revision, required this.blocks, this.references = const []});
  PromptBlocks.fromJson(Map j)
    : revision = j['revision'] as int,
      blocks = [for (final b in j['blocks'] as List) PromptBlock.fromJson(b as Map)],
      references = [
        for (final g in j['references'] as List? ?? const []) PromptReferenceGroup.fromJson(g as Map),
      ];
  final int revision;
  final List<PromptBlock> blocks;
  final List<PromptReferenceGroup> references;
  Map<String, dynamic> toJson() => {
    'revision': revision,
    'blocks': [for (final b in blocks) b.toJson()],
  };
}

class PodVersion {
  const PodVersion(this.revision, this.title);
  final int revision;
  final String title;
  factory PodVersion.fromJson(Object? value) => switch (value) {
    {'revision': int revision, 'title': String title} => PodVersion(revision, title),
    _ => throw const FormatException('Invalid capsule version'),
  };
}

class PodSource extends PodVersion {
  const PodSource(
    this.id,
    super.revision,
    super.title,
    this.code,
    this.files, {
    this.description = '',
    this.icon = '',
    this.color = '',
  });
  final String description, icon, color;
  final String id;
  final String? code;
  final Map<String, String> files;
  factory PodSource.fromJson(Object? value) {
    if (value case {'id': String id, 'revision': int revision, 'title': String title}) {
      final code = value['code'];
      final files = value['files'];
      if ((code is String && files == null) ||
          (files is Map &&
              code == null &&
              (files['server.js'] is String ||
                  files['capsule.json'] is String ||
                  files['script.json'] is String))) {
        return PodSource(
          id,
          revision,
          title,
          code as String?,
          files is Map ? Map<String, String>.unmodifiable(files.cast<String, String>()) : const {},
          description: value['description'] as String? ?? '',
          icon: value['icon'] as String? ?? '',
          color: value['color'] as String? ?? '',
        );
      }
    }
    throw const FormatException('Invalid capsule source');
  }
  // Explicit allowlist: never export identity, permissions or runtime data.
  String exportJson() => jsonEncode({
    'format': 'unum-capsule-v1',
    'title': title,
    if (description.isNotEmpty) 'description': description,
    if (icon.isNotEmpty) 'icon': icon,
    if (color.isNotEmpty) 'color': color,
    if (code != null) 'code': code else 'files': files,
  });
}

class CapsulePage {
  const CapsulePage(this.items, [this.nextCursor]);
  final List<PodSummary> items;
  final String? nextCursor;

  factory CapsulePage.fromJson(Object? data) {
    final rows = data is Map ? data['items'] : data;
    final cursor = data is Map ? data['next_cursor'] : null;
    if (rows is! List || (cursor != null && cursor is! String)) {
      throw const FormatException('Invalid capsule page');
    }
    final byId = <String, PodSummary>{};
    for (final value in rows) {
      final item = PodSummary.fromJson(value);
      byId[item.id] = item;
    }
    return CapsulePage(byId.values.toList(), cursor as String?);
  }
}

/// Keep the complete declaration for review. Unknown actions must not be
/// silently omitted from a consent prompt.
class RefreshBlocker {
  RefreshBlocker._(this.type, this.action, this.message, this.button, this.onResolved, this.timeoutMs);
  final String type, action;
  final String? message, button, onResolved;
  final int? timeoutMs;

  factory RefreshBlocker.fromJson(Object? value) {
    if (value case {'type': String type, 'action': String action}
        when (type == 'modal' || type == 'loading') &&
            (action == 'dismiss' || action == 'wait') &&
            (value['onResolved'] == null || value['onResolved'] == 'report_error') &&
            value['message'] is String? &&
            value['button'] is String? &&
            value['timeoutMs'] is int?) {
      return RefreshBlocker._(
        type,
        action,
        value['message'] as String?,
        value['button'] as String?,
        value['onResolved'] as String?,
        value['timeoutMs'] as int?,
      );
    }
    throw const FormatException('Invalid refresh blocker');
  }

  Map<String, Object?> toJson() => {
    'type': type,
    'action': action,
    if (message != null) 'message': message,
    if (button != null) 'button': button,
    if (onResolved != null) 'onResolved': onResolved,
    if (timeoutMs != null) 'timeoutMs': timeoutMs,
  };
}

/// What a capsule declares it needs to refresh itself. Never a grant.
class RefreshRequest {
  const RefreshRequest({
    required this.tool,
    this.calls = const [],
    this.fetch = const [],
    this.sends = const [],
    this.profile,
    this.profileName,
    this.origins = const [],
    this.blockers = const [],
    this.minInterval = Duration.zero,
  });
  final String tool;

  /// Browser profile ID. Null without browser access.
  final String? profile;

  /// The profile's current name, for display only.
  final String? profileName;
  final List<String> calls, fetch, origins;
  final List<RefreshBlocker> blockers;

  /// False once the profile was deleted. The server then refuses any grant.
  bool get available => profile == null || profileName != null;

  /// The [fetch] addresses that may also receive data.
  final List<String> sends;
  final Duration minInterval;

  /// Every site the run can reach, for consent and the sign-in fallback.
  List<String> get sites => {...origins, ...fetch}.toList();

  /// Identifies the reviewed declaration, not a capsule revision.
  String get fingerprint =>
      jsonEncode([tool, calls, fetch, sends, profile, origins, if (blockers.isNotEmpty) blockers]);

  static List<String> _strings(Object? value) => switch (value) {
    null => const [],
    final List items when items.every((item) => item is String) => items.cast<String>(),
    _ => throw const FormatException('Invalid capsule refresh request'),
  };

  // Mirrors runtime::Grant. Without methods every method is allowed.
  static List<(String, bool)> _scopes(Object? value) => [
    if (value is List)
      for (final item in value)
        switch (item) {
          {'url': String url} => (
            url,
            switch (_strings(item['methods'])) {
              [] => true,
              final methods => methods.any((m) => m != 'GET' && m != 'HEAD'),
            },
          ),
          _ => throw const FormatException('Invalid capsule refresh request'),
        },
  ];

  factory RefreshRequest.fromJson(Object? json) => switch (json) {
    {'tool': String tool} => RefreshRequest(
      tool: tool,
      calls: _strings(json['calls']),
      fetch: [for (final scope in _scopes(json['fetch'])) scope.$1],
      sends: [
        for (final (url, sends) in _scopes(json['fetch']))
          if (sends) url,
      ],
      profile: json['profile'] as String?,
      profileName: json['profile_name'] as String?,
      origins: _strings(json['origins']),
      blockers: switch (json['blockers']) {
        null => const [],
        final List items => items.map(RefreshBlocker.fromJson).toList(growable: false),
        _ => throw const FormatException('Invalid refresh blockers'),
      },
      minInterval: Duration(seconds: json['min_interval_seconds'] as int? ?? 0),
    ),
    _ => throw const FormatException('Invalid capsule refresh request'),
  };
}

enum RefreshState {
  idle('idle'),
  running('running'),
  succeeded('succeeded'),
  failed('failed'),
  loginRequired('login_required'),
  needsAttention('needs_attention'),
  cancelled('cancelled');

  const RefreshState(this.wire);
  final String wire;
}

class RefreshStatus {
  const RefreshStatus(
    this.state, {
    this.run,
    this.startedAt,
    this.finishedAt,
    this.lastSuccessAt,
    this.generation = 0,
    this.message,
    this.loginUrl,
  });
  final RefreshState state;
  final String? run, message, loginUrl;
  final int? startedAt, finishedAt, lastSuccessAt;
  final int generation;
  bool get running => state == RefreshState.running;

  factory RefreshStatus.fromJson(Object? json) {
    if (json case {'state': String name, 'generation': int generation}) {
      final state = RefreshState.values.where((s) => s.wire == name).firstOrNull;
      if (state != null) {
        return RefreshStatus(
          state,
          generation: generation,
          run: json['run'] as String?,
          startedAt: json['started_at'] as int?,
          finishedAt: json['finished_at'] as int?,
          lastSuccessAt: json['last_success_at'] as int?,
          message: json['message'] as String?,
          loginUrl: json['login_url'] as String?,
        );
      }
    }
    throw const FormatException('Invalid capsule refresh status');
  }
}

class PodSummary {
  const PodSummary(
    this.id,
    this.title,
    this.revision, {
    this.description = '',
    this.icon = '',
    this.color = '',
    this.browser = false,
    this.runAllowed = true,
    this.hasBrowser = false,
    this.hasView = false,
    this.hasHistory = false,
    this.tools = const [],
    this.internet = false,
    this.personalData = false,
    this.generation = 0,
    this.refresh = false,
    this.refreshRequest,
  });

  /// Effective policy decision. [refreshRequest] is only the capsule's declaration.
  final bool refresh;
  final RefreshRequest? refreshRequest;
  bool get canRefresh => hasView && runAllowed && refresh;
  final String description, icon, color;
  final int generation;
  final List<String> tools;
  final bool personalData, internet, browser, hasBrowser, hasView, hasHistory;
  final bool runAllowed;
  bool get canRunBrowser => hasView && runAllowed && hasBrowser && browser;
  final String id, title;
  final int revision;
  factory PodSummary.fromJson(Object? json) => switch (json) {
    {'id': String id, 'title': String title, 'revision': int revision} => PodSummary(
      id,
      title,
      revision,
      description: json['description'] as String? ?? '',
      icon: json['icon'] as String? ?? '',
      color: json['color'] as String? ?? '',
      browser: json['browser'] == true,
      runAllowed: json['run_allowed'] as bool? ?? true,
      hasView: json['has_view'] == true,
      hasHistory: json['has_history'] == true,
      tools: switch (json['tools']) {
        null => const [],
        final List items when items.every((item) => item is String) => items.cast<String>(),
        _ => throw const FormatException('Invalid capsule tools'),
      },
      hasBrowser: json['has_browser'] == true,
      internet: json['internet'] == true,
      personalData: json['personal_data'] == true,
      generation: json['generation'] as int? ?? 0,
      refresh: json['refresh'] == true,
      refreshRequest: switch (json['refresh_request']) {
        null => null,
        final value => RefreshRequest.fromJson(value),
      },
    ),
    _ => throw const FormatException('Invalid capsule summary'),
  };
}

class PodBundle {
  const PodBundle(this.revision, this.generation, this.html, this.css, this.js, [this.assets = const {}]);
  final Map<String, String> assets;
  final int revision, generation;
  final String html, css, js;
  factory PodBundle.fromJson(Object? json) => switch (json) {
    {
      'revision': int revision,
      'generation': int generation,
      'html': String html,
      'css': String css,
      'js': String js,
    } =>
      PodBundle(
        revision,
        generation,
        html,
        css,
        js,
        ((json as Map)['assets'] as Map?)?.cast<String, String>() ?? const {},
      ),
    _ => throw const FormatException('Invalid capsule bundle'),
  };
}

/// Owner API sends data, not a navigable URL or caller-provided HTTP headers.
class PodRequest {
  const PodRequest({required this.method, required this.path, this.body, this.contentType});
  final String method, path;
  final String? body, contentType;
  Map<String, dynamic> toJson() => {
    'method': method,
    'path': path,
    if (body != null) 'body': body,
    if (contentType != null) 'content_type': contentType,
  };
}

class PodResponse {
  const PodResponse(this.status, this.body, this.contentType);
  final int status;
  final String body, contentType;
  factory PodResponse.fromJson(Object? json) => switch (json) {
    {'status': int status, 'body': String body, 'content_type': String type} => PodResponse(
      status,
      body,
      type,
    ),
    _ => throw const FormatException('Invalid capsule response'),
  };
}

class PodHttpOutput {
  const PodHttpOutput(this.revision, this.generation, this.response, {this.stream});
  final String? stream;
  final int revision, generation;
  final PodResponse response;
  static String? _streamId(Object? value) {
    if (value == null) return null;
    if (value is String && RegExp(r'^[\da-fA-F]{8}(-[\da-fA-F]{4}){3}-[\da-fA-F]{12}$').hasMatch(value)) {
      return value;
    }
    throw const FormatException('Invalid capsule stream ID');
  }

  factory PodHttpOutput.fromJson(Object? json) => switch (json) {
    {'revision': int revision, 'generation': int generation, 'response': final response} => PodHttpOutput(
      revision,
      generation,
      PodResponse.fromJson(response),
      stream: _streamId(json['stream']),
    ),
    _ => throw const FormatException('Invalid capsule HTTP result'),
  };
}

class PodView {
  const PodView(this.revision, this.generation, this.html);
  final int revision, generation;
  final String html;
  factory PodView.fromJson(Object? json) => switch (json) {
    {'revision': int revision, 'generation': int generation, 'html': String html} => PodView(
      revision,
      generation,
      html,
    ),
    _ => throw const FormatException('Invalid capsule view'),
  };
}

class ProfileLogin {
  const ProfileLogin(this.id, this.name, this.origins);
  final String id, name;
  final List<String> origins;
  String get details => origins.where((site) => site != name).join('\n');
}

/// Only [id] identifies a profile. The user can change the labels at any time.
class BrowserProfile {
  const BrowserProfile(this.id, this.name, [this.logins = const [], this.description = '']);
  BrowserProfile.fromJson(Map<String, dynamic> data)
    : id = data['id'],
      name = data['name'],
      description = data['description'],
      logins = [
        for (final login in data['logins'] as List) ProfileLogin(login['id'], login['name'], _origins(login)),
      ];
  final String id, name;

  /// The user's own note on when to use this profile.
  final String description;
  final List<ProfileLogin> logins;
}

/// Safe identity only. Message and prompt input belong to the sealed viewer.
enum BrowserDialogKind { alert, confirm, prompt, beforeunload }

class BrowserDialog {
  BrowserDialog.fromJson(Map<String, dynamic> data)
    : id = data['id'] as String,
      origin = data['origin'] as String,
      kind = BrowserDialogKind.values.byName(data['kind'] as String);

  final String id, origin;
  final BrowserDialogKind kind;
}

/// Only display a web origin. Never use a path, userinfo or a placeholder as one.
String browserOrigin(String? value) {
  final uri = Uri.tryParse(value ?? '');
  if (uri == null || !['https', 'http'].contains(uri.scheme) || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return '';
  }
  return uri.origin;
}

class BrowserTab {
  BrowserTab.fromJson(Map<String, dynamic> data)
    : id = data['id'],
      profile = data['profile'],
      profileName = data['profile_name'],
      tab = data['tab'],
      origin = browserOrigin(data['origin']),
      blockedOrigin = browserOrigin(data['blocked_origin']),
      manual = data['manual'],
      activity = (data['activity'] as List).cast<String>();
  final String id, profile, profileName, tab, origin, blockedOrigin;
  final bool manual;
  final List<String> activity;
  String get label => '$profileName · $tab';
}

enum CapsuleDecision { inherit, allow, ask, deny }

class CapsuleCredential {
  CapsuleCredential.fromJson(Map<String, dynamic> json)
    : title = json['title'] as String,
      kind = json['kind'] as String,
      origins = _origins(json),
      fields = (json['fields'] as List?)?.cast<String>() ?? const [],
      boundOrigins = List<String>.from(json['bound_origins'] ?? []),
      id = json['id'] as String?;
  final String title, kind;
  final List<String> origins, fields, boundOrigins;
  String? id;
  void bind(String? next) {
    if (id != next) boundOrigins.clear();
    id = next;
  }

  List<SecretInfo> choices(Iterable<SecretInfo> secrets) =>
      vaultChoices(secrets, kind: kind, origins: origins, fields: fields);
  bool matches(SecretInfo secret) => choices([secret]).isNotEmpty;
  Map<String, dynamic> toJson() => {
    'title': title,
    'kind': kind,
    'origins': origins,
    'fields': fields,
    'bound_origins': boundOrigins,
    'id': id,
  };
}

/// Editable snapshot of the exact scopes returned for one source revision.
class CapsuleAccess {
  CapsuleAccess.fromJson(Map<String, dynamic> json)
    : sourceRevision = json['source_revision'] as int?,
      accessToken = json['revision'] as int,
      tools = _rules(json['tools']),
      network = _rules(json['network']),
      credentials = (json['credentials'] as Map<String, dynamic>).map(
        (k, v) => MapEntry(k, CapsuleCredential.fromJson(v)),
      ),
      environments = Map<String, String?>.from(json['environments']),
      profiles = Map<String, String?>.from(json['profiles']);
  // Absent on older servers: never authorize changes without a source match.
  final int? sourceRevision;
  // The wire field `revision` is an opaque compare-and-swap token.
  final int accessToken;
  final Map<String, CapsuleDecision> tools, network;
  final Map<String, CapsuleCredential> credentials;
  final Map<String, String?> environments, profiles;
  static Map<String, CapsuleDecision> _rules(Map<String, dynamic> rules) =>
      rules.map((k, v) => MapEntry(k, CapsuleDecision.values.byName(v)));
  Map<String, dynamic> toJson() => {
    'source_revision': sourceRevision,
    'revision': accessToken,
    'tools': tools.map((k, v) => MapEntry(k, v.name)),
    'network': network.map((k, v) => MapEntry(k, v.name)),
    'credentials': credentials.map((k, v) => MapEntry(k, v.toJson())),
    'environments': environments,
    'profiles': profiles,
  };
}

class CoreApi {
  final String? setupTicket;
  final void Function(Uri)? onMutation;
  final void Function(ApiException)? onFailure;
  final void Function()? onSuccess;
  CoreApi(
    this.config, {
    http.Client? client,
    this.setupTicket,
    this.onMutation,
    this.onFailure,
    this.onSuccess,
  }) : _http = _transport(config, client);

  static http.Client _transport(CoreConfig config, http.Client? client) {
    final connect = config.connectClient;
    if (connect != null) {
      if (client != null) throw ArgumentError('Cannot mix Connect and direct transports');
      return connect;
    }
    if (client is ConnectReadClient) throw ArgumentError('Use CoreConfig.connect');
    return config.backend?.client ?? client ?? http.Client();
  }

  final CoreConfig config;
  final http.Client _http;

  Map<String, String> get _headers => config.connectClient != null
      ? const {}
      : {
          'content-type': 'application/json',
          if (config.token != null) 'authorization': 'Bearer ${config.token}',
        };

  // A stalled mobile connection may never finish a read. Time out metadata
  // requests at the transport boundary, before parsing or applying a result.
  // Writes and large object transfers are deliberately not retried here.
  Future<http.Response> _metadata(Uri url) =>
      _http.get(url, headers: _headers).timeout(const Duration(seconds: 15));

  // Setup and auth -----------------------------------------------------------

  Future<ServerStatus> status() async {
    try {
      return ServerStatus.fromJson(
        await _json(_http.get(config.http('/api/status')).timeout(const Duration(seconds: 8)))
            as Map<String, dynamic>,
      );
    } on TypeError {
      throw ApiException(0, currentMessages.coreTheServerDidNotAnswerLikeAn);
    }
  }

  Future<Map<String, dynamic>> oidc(String action, Map<String, Object> input) async {
    final result = await _json(
      _http.post(config.http('/api/auth/oidc/$action'), headers: _headers, body: jsonEncode(input)),
    );
    return result as Map<String, dynamic>? ?? {};
  }

  Future<void> checkSetup(String code) async {
    await _json(
      _http.post(
        config.http('/api/setup/check'),
        headers: _headers,
        body: jsonEncode({'setup_code': code, 'setup_ticket': ?setupTicket}),
      ),
    );
  }

  /// Returns the session token.
  Future<String> setup({
    ({String origin, bool remote, bool mobile})? externalServices,
    String permissionMode = 'auto',
    required String setupCode,
    required String email,
    required String password,
    ({String draftId, String? name, String defaultModel})? connection,
    required String deviceName,
  }) async {
    final body = await _json(
      _http.post(
        config.http('/api/setup'),
        headers: _headers,
        body: jsonEncode({
          'setup_code': setupCode,
          if (externalServices case final service?)
            'external_services': {
              'origin': service.origin,
              'remote_access_enabled': service.remote,
              'mobile_notifications_enabled': service.mobile,
              'policy': 1,
            },
          'email': email,
          'permission_mode': permissionMode,
          'setup_ticket': ?setupTicket,
          'password': password,
          if (connection != null)
            'connection': {
              'draft_id': connection.draftId,
              'name': ?connection.name,
              'default_model': connection.defaultModel,
            },
          'device_name': deviceName,
        }),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  /// Returns the session token.
  Future<String> login({required String email, required String password, required String deviceName}) async {
    final body = await _json(
      _http.post(
        config.http('/api/auth/login'),
        headers: _headers,
        body: jsonEncode({'email': email, 'password': password, 'device_name': deviceName}),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  /// Read-only: ephemeral hub key, sealed watch/ack commands and frame/protected events.
  WebSocketChannel? watchBrowserSocket(String conversation, String tab) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/browser-watch/$conversation/$tab'));

  /// One owner tab per socket. Addresses travel only inside sealed navigate packets.
  WebSocketChannel? directBrowserSocket(String profile) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/direct-browser/${Uri.encodeComponent(profile)}'));

  /// Sign in again for a capsule refresh. The server accepts it only for the
  /// profile and revision the owner approved, without developer diagnostics.
  /// Unlike an ordinary channel, its stream ends after the peer has closed.
  WebSocketChannel? capsuleBrowserSocket(String profile, String capsule, int revision) {
    if (config.backend != null) return null;
    final uri = config.ws('/ws/direct-browser/${Uri.encodeComponent(profile)}');
    return connectClosing(
      uri.replace(queryParameters: {...uri.queryParameters, 'capsule': capsule, 'revision': '$revision'}),
    );
  }

  /// Sealed browser frames and input. Null for local demo sessions.
  WebSocketChannel? browserSocket(String conversation, String request) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/browser/$conversation/$request'));

  Future<void> resetPassword({required String email, required String code, required String password}) =>
      _json(
        _http.post(
          config.http('/api/auth/reset'),
          headers: _headers,
          body: jsonEncode({'email': email, 'code': code, 'password': password}),
        ),
      );

  Future<AccountInfo> _account(Future<http.Response> response) async =>
      AccountInfo.fromJson(await _json(response) as Map<String, dynamic>);

  Future<AccountInfo> me() => _account(_metadata(config.http('/api/me')));
  Future<AccountInfo> updateProfile({required String email, required String displayName}) => _account(
    _http.patch(
      config.http('/api/me'),
      headers: _headers,
      body: jsonEncode({'email': email, 'display_name': displayName}),
    ),
  );
  Future<AdminResources> adminResources() async => AdminResources.fromJson(
    await _json(_metadata(config.http('/api/admin/resources'))) as Map<String, dynamic>,
  );

  Future<AdminResources> updateAdminResources(int revision, Map<String, int> values) async =>
      AdminResources.fromJson(
        await _json(
          _http.put(
            config.http('/api/admin/resources'),
            headers: _headers,
            body: jsonEncode({'revision': revision, 'values': values}),
          ),
        ) as Map<String, dynamic>,
      );

  Future<List<AccountInfo>> users() async {
    final body = await _json(_metadata(config.http('/api/admin/users')));
    return (body as List).cast<Map<String, dynamic>>().map(AccountInfo.fromJson).toList();
  }

  Future<AccountInfo> createUser({
    required String email,
    required String displayName,
    required AccountRole role,
    required String password,
  }) => _account(
    _http.post(
      config.http('/api/admin/users'),
      headers: _headers,
      body: jsonEncode({
        'email': email,
        'display_name': displayName,
        'role': role.name,
        'password': password,
      }),
    ),
  );
  Future<AccountInfo> updateUser(
    String id, {
    String? email,
    String? displayName,
    AccountRole? role,
    AccountStatus? status,
  }) => _account(
    _http.patch(
      config.http('/api/admin/users/$id'),
      headers: _headers,
      body: jsonEncode({
        'email': ?email,
        'display_name': ?displayName,
        'role': ?role?.name,
        'status': ?status?.name,
      }),
    ),
  );
  Future<void> revokeUserSessions(String id) =>
      _json(_http.delete(config.http('/api/admin/users/$id/sessions'), headers: _headers));
  Future<String> issueResetCode(String id) async {
    final body = await _json(
      _http.post(config.http('/api/admin/users/$id/password-reset'), headers: _headers),
    ) as Map<String, dynamic>;
    return body['code'] as String;
  }

  Future<void> logout() => _json(_http.post(config.http('/api/auth/logout'), headers: _headers));

  Future<void> changePassword(String current, String next) => _json(
    _http.post(
      config.http('/api/auth/password'),
      headers: _headers,
      body: jsonEncode({'current_password': current, 'new_password': next}),
    ),
  );

  Future<List<SessionInfo>> sessions() async {
    final body = await _json(_metadata(config.http('/api/sessions')));
    return (body as List).map((e) => SessionInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<List<OnlineDevice>> devices() async {
    final body = await _json(_metadata(config.http('/api/devices')));
    return (body as List).map((e) => OnlineDevice.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Success means queued only. Read devices again for the target's status.
  Future<void> requestDeviceUpdate(String connectionId) async {
    final body = await _json(_http.post(config.http('/api/devices/$connectionId/update'), headers: _headers));
    if (body case {'ok': true}) return;
    throw ApiException(0, currentMessages.errorResponse);
  }

  Future<void> renameSession(String id, String name) async {
    final request = http.Request('PATCH', config.http('/api/sessions/${_connectId(id)}'))
      ..followRedirects = false
      ..headers.addAll(_headers)
      ..body = jsonEncode({'name': name.trim()});
    await _json(_http.send(request).then(http.Response.fromStream));
  }

  Future<void> revokeSession(String id) =>
      _json(_http.delete(config.http('/api/sessions/$id'), headers: _headers));

  // Conversations --------------------------------------------------------------

  Future<ChatSettings> chatSettings() async =>
      ChatSettings.fromJson(await _json(_metadata(config.http('/api/settings/chat'))) as Map);

  Future<ChatSettings> updateChatSetting(ChatSetting field, String value) async => ChatSettings.fromJson(
    await _json(
      _http.patch(
        config.http('/api/settings/chat'),
        headers: _headers,
        body: jsonEncode({field.name: value}),
      ),
    ) as Map,
  );

  Future<AgentProfiles> agents() async =>
      AgentProfiles.fromJson(await _json(_metadata(config.http('/api/agents'))) as Map);

  Future<AgentPreview> agentPreview(String id) async => AgentPreview.fromJson(
    await _json(_metadata(config.http('/api/agents/${Uri.encodeComponent(id)}/preview')))
        as Map<String, dynamic>,
  );

  Future<AgentProfiles> saveAgents(AgentProfiles value) async => AgentProfiles.fromJson(
    await _json(_http.put(config.http('/api/agents'), headers: _headers, body: jsonEncode(value.toJson())))
        as Map,
  );

  Future<void> diagnostics(bool enabled) => _json(
    _http.put(config.http('/api/diagnostics'), headers: _headers, body: jsonEncode({'enabled': enabled})),
  );

  Future<PromptBlocks> prompts() async =>
      PromptBlocks.fromJson(await _json(_metadata(config.http('/api/prompts'))) as Map);

  /// Discards every edit and custom prompt of the account.
  Future<PromptBlocks> resetPrompts() async =>
      PromptBlocks.fromJson(await _json(_http.delete(config.http('/api/prompts'), headers: _headers)) as Map);

  Future<PromptBlocks> savePrompts(PromptBlocks value) async => PromptBlocks.fromJson(
    await _json(_http.put(config.http('/api/prompts'), headers: _headers, body: jsonEncode(value.toJson())))
        as Map,
  );

  Future<List<ConversationSummary>> conversations() async {
    final body = await _json(
      _http.get(config.http('/api/conversations'), headers: _headers).timeout(const Duration(seconds: 10)),
    );
    return (body as List).map((e) => ConversationSummary.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<int> projectConversationCount(String id) async {
    final uri = config.http('/api/projects/${Uri.encodeComponent(id)}/conversation-count');
    return await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10))) as int;
  }

  Future<SearchPage> search(String q, {String scope = 'all', int offset = 0}) async {
    final uri = config
        .http('/api/search')
        .replace(queryParameters: {'q': q, 'scope': scope, 'offset': '$offset'});
    return SearchPage.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<ConversationPage> conversationPage({String? project, String? cursor}) async {
    final uri = config
        .http('/api/conversations/page')
        .replace(queryParameters: {'limit': '50', 'project': ?project, 'cursor': ?cursor});
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return ConversationPage.fromJson(body as Map<String, dynamic>);
  }

  // Read a bounded raw slice independently of the history cursor. Never ask
  // for compact groups on this endpoint when resolving their contents.
  Future<List<TranscriptItem>> toolSlice(
    String id, {
    required bool archived,
    required int start,
    required int end,
  }) async {
    final path = archived ? 'archive' : 'items';
    final base = config.http('/api/conversations/${Uri.encodeComponent(id)}/$path');
    final result = <TranscriptItem>[];
    while (end > start) {
      final uri = base.replace(
        queryParameters: {'before': '$end', 'limit': '${end - start}', 'bounded_items': 'true'},
      );
      final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
      final page = TranscriptPage.fromJson(body as Map<String, dynamic>);
      if (page.items.isEmpty || page.itemStart < 0 || page.itemStart + page.items.length != end) {
        throw const FormatException('Invalid step page');
      }
      final rows = page.items.skip((start - page.itemStart).clamp(0, page.items.length));
      if (rows.any((row) => row is! ToolItem && row is! SummaryItem)) {
        throw const FormatException('Unexpected step');
      }
      result.insertAll(0, rows);
      end = page.itemStart;
    }
    return result;
  }

  Future<TranscriptPage> transcriptPage(String id, {required int before}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/items')
        .replace(
          queryParameters: {
            'before': '$before',
            'limit': '50',
            'bounded_items': 'true',
            'lazy_tools': 'true',
          },
        );
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return TranscriptPage.fromJson(body as Map<String, dynamic>);
  }

  Future<ConversationSummary?> conversationSummary(String id) async {
    final uri = config.http('/api/conversations/${Uri.encodeComponent(id)}/summary');
    try {
      final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
      return ConversationSummary.fromJson(body as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<ConversationSummary> branch(
    String id,
    int turn, {
    required bool regenerate,
    String? editedText,
    List<String>? keepAttachments,
  }) async {
    // Older servers fork even on retry. Never silently fall back to that behavior.
    final action = regenerate ? 'regenerate' : 'branch';
    final body = await _json(
      _http.post(
        config.http('/api/conversations/$id/$action'),
        headers: _headers,
        body: jsonEncode({
          'turn': turn,
          'regenerate': regenerate,
          'edited_text': ?editedText,
          'keep_attachments': ?keepAttachments,
        }),
      ),
    );
    return ConversationSummary.fromJson(body as Map<String, dynamic>);
  }

  Future<void> markConversationRead(String id, int seq) => _json(
    _http.post(
      config.http('/api/conversations/$id/read'),
      headers: _headers,
      body: jsonEncode({'result_seq': seq}),
    ),
  );

  Future<ArchiveList> archiveList({String query = '', String? cursor}) async {
    final uri = config
        .http('/api/conversations/archived')
        .replace(queryParameters: {'limit': '50', if (query.isNotEmpty) 'q': query, 'cursor': ?cursor});
    return ArchiveList.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<int> archiveCount({String? project, int? days}) async {
    final uri = config
        .http('/api/conversations/archived/count')
        .replace(queryParameters: {'project': ?project, if (days != null) 'days': '$days'});
    return await _json(_metadata(uri)) as int;
  }

  Future<TranscriptPage> archivedItems(String id, {int? before}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/archive')
        .replace(
          queryParameters: {
            'limit': '50',
            'bounded_items': 'true',
            'lazy_tools': 'true',
            if (before != null) 'before': '$before',
          },
        );
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return TranscriptPage.fromJson(body as Map<String, dynamic>);
  }

  Future<void> archiveConversation(String id) =>
      _json(_http.post(config.http('/api/conversations/$id/archive'), headers: _headers));

  Future<void> restoreConversation(String id) =>
      _json(_http.post(config.http('/api/conversations/$id/restore'), headers: _headers));

  Future<void> setArchiveDays(int days, int maxDeletions) => _json(
    _http.put(
      config.http('/api/conversations/retention'),
      headers: _headers,
      body: jsonEncode({'days': days, 'max_deletions': maxDeletions}),
    ),
  );

  Future<void> deleteConversation(String id) =>
      _json(_http.delete(config.http('/api/conversations/$id'), headers: _headers));

  /// Detailed, cumulative snapshots for one inspector. Reconnection replaces
  /// the snapshot; cancelling the subscription never stops the worker.
  Stream<SubagentRun> watchSubagent(String conversationId, String runId) {
    if (config.backend != null) return const Stream.empty();
    final uri = config.ws('/ws/subagents/$conversationId/$runId');
    late final StreamController<SubagentRun> controller;
    WebSocketChannel? socket;
    Timer? retry;
    var failures = 0;
    var cancelled = false;

    Future<void> connect() async {
      try {
        final channel = WebSocketChannel.connect(uri);
        socket = channel;
        await channel.ready.timeout(const Duration(seconds: 10));
        if (cancelled) return;
        await for (final data in channel.stream) {
          if (cancelled) return;
          final run = SubagentRun.fromJson(jsonDecode(data as String) as Map<String, dynamic>);
          if (run.id != runId) throw const FormatException();
          failures = 0;
          controller.add(run);
          if (!run.active) {
            unawaited(controller.close());
            return;
          }
        }
      } catch (_) {
        // Transport errors can contain the authenticated URL. Never surface it.
      } finally {
        unawaited(socket?.sink.close());
        socket = null;
      }
      if (cancelled) return;
      if (++failures > 3) {
        controller.addError(const ApiException(0, ChatConnection.disconnected));
        unawaited(controller.close());
      } else {
        retry = Timer(Duration(milliseconds: 500 * failures), connect);
      }
    }

    controller = StreamController<SubagentRun>(
      onListen: connect,
      onCancel: () {
        cancelled = true;
        retry?.cancel();
        unawaited(socket?.sink.close());
        socket = null;
      },
    );
    return controller.stream;
  }

  Future<void> stopSubagent(String id) =>
      _json(_http.post(config.http('/api/subagents/$id/stop'), headers: _headers));

  Future<int> unreadSchedules() async => await _json(_metadata(config.http('/api/schedules/unread'))) as int;
  Future<ScheduleIndex> schedules({String? id, String? q, String? state, String? cursor}) async {
    final uri = config
        .http('/api/schedules')
        .replace(queryParameters: {'id': ?id, 'q': ?q, 'state': ?state, 'cursor': ?cursor});
    return ScheduleIndex.fromJson(await _json(_metadata(uri)) as ScheduleJson);
  }

  Future<void> scheduleSettings(bool enabled, String access) => _json(
    _http.put(
      config.http('/api/schedules'),
      headers: _headers,
      body: jsonEncode({'enabled': enabled, 'access': access}),
    ),
  );
  Future<List<int>> previewSchedule(ScheduleJson trigger) async => (await _json(
    _http.post(config.http('/api/schedules/preview'), headers: _headers, body: jsonEncode(trigger)),
  ) as List).cast<int>();
  Future<String> createSchedule(ScheduleJson definition) async =>
      await _json(_http.post(config.http('/api/schedules'), headers: _headers, body: jsonEncode(definition)))
          as String;
  Future<void> changeSchedule(ScheduledTask task, String operation, [ScheduleJson? definition]) => _json(
    _http.post(
      config.http('/api/schedules/${task.id}'),
      headers: _headers,
      body: jsonEncode({'operation': operation, 'revision': task.revision, 'definition': definition}),
    ),
  );
  Future<List<ScheduleRun>> scheduleHistory(String id, {int? before, int limit = 30}) async => (await _json(
    _metadata(
      config
          .http('/api/schedules/$id')
          .replace(queryParameters: {'before': ?before?.toString(), 'limit': '$limit'}),
    ),
  ) as List).cast<ScheduleJson>().map(ScheduleRun.fromJson).toList();

  // Built-in notes

  Future<String> noteAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/features')))) as Map)['notes'] as String;
  Future<void> setNoteAccess(String value) => _json(
    _http.patch(config.http('/api/settings/features'), headers: _headers, body: jsonEncode({'notes': value})),
  );
  Uri _notes(String path, String? project, [int? revision]) => config
      .http('/api/notes$path')
      .replace(queryParameters: {'project_id': ?project, 'revision': ?revision?.toString()});
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async {
    final j = await _json(
      _http.post(
        _notes('/search', project),
        headers: _headers,
        body: jsonEncode({'query': query, 'offset': offset}),
      ),
      // This POST is a read. Invalidating notes here cancels the pending query.
      readOnly: true,
    ) as Map<String, dynamic>;
    return (
      (j['results'] as List).cast<Map<String, dynamic>>().map(Note.fromJson).toList(),
      j['has_more'] as bool,
    );
  }

  Future<Note> readNote(String id, String? project) async => Note.fromJson(
    await _json(_metadata(_notes('/${Uri.encodeComponent(id)}', project))) as Map<String, dynamic>,
  );
  Future<void> saveNote(String? project, Note? n, String title, String content) => _json(
    _http.post(
      _notes('', project),
      headers: _headers,
      body: jsonEncode({'id': ?n?.id, 'revision': ?n?.revision, 'title': title, 'content': content}),
    ),
  );
  Future<void> deleteNote(Note n) =>
      _json(_http.delete(_notes('/${n.id}', n.project, n.revision), headers: _headers));

  // Projects -------------------------------------------------------------------

  Future<ProjectPage> projectPage({String? cursor}) async {
    final uri = config.http('/api/projects').replace(queryParameters: {'limit': '100', 'cursor': ?cursor});
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return ProjectPage.fromJson(body);
  }

  Future<Project?> projectById(String id) async {
    try {
      final json = await _json(_metadata(config.http('/api/projects/${Uri.encodeComponent(id)}')));
      return Project.fromJson(json as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  // Pickers and duplicate-folder checks need a complete directory on demand.
  // Publish it atomically, never a partial prefix after a failed refresh.
  Future<List<Project>> projects() async {
    final directory = <String, Project>{};
    final seen = <String>{};
    String? cursor;
    do {
      final page = await projectPage(cursor: cursor);
      for (final project in page.items) {
        directory[project.id] = project;
      }
      cursor = page.nextCursor;
      if (cursor != null && !seen.add(cursor)) throw const ApiException(500, 'Repeated project cursor');
    } while (cursor != null);
    return directory.values.toList();
  }

  Future<Project> createProject({
    required String name,
    required String env,
    required String path,
    bool createFolder = false,
  }) async => Project.fromJson(
    await _json(
      _http.post(
        config.http('/api/projects'),
        headers: _headers,
        body: jsonEncode({'name': name, 'env': env, 'path': path, 'create_folder': createFolder}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<Project> renameProject(String id, String name) async => Project.fromJson(
    await _json(
      _http.put(config.http('/api/projects/$id'), headers: _headers, body: jsonEncode({'name': name})),
    ) as Map<String, dynamic>,
  );

  Future<void> deleteProject(String id) =>
      _json(_http.delete(config.http('/api/projects/$id'), headers: _headers));

  Future<({List<String> paths, String? cursor, bool truncated})> searchDirs(
    String env,
    String query,
    bool hidden,
    String? cursor,
  ) async {
    final body = await _json(
      _http.get(
        config
            .http('/api/envs/$env/search-dirs')
            .replace(queryParameters: {'query': query, 'hidden': '$hidden', 'cursor': ?cursor}),
        headers: _headers,
      ),
    ) as Map<String, dynamic>;
    return (
      paths: (body['paths'] as List).cast<String>(),
      cursor: body['cursor'] as String?,
      truncated: body['truncated'] == true,
    );
  }

  Future<({List<String> names, int total})> envDirPage(
    String env,
    String path, {
    required int offset,
    required int limit,
    required bool hidden,
  }) async {
    final body = await _json(
      _http.get(
        config
            .http('/api/envs/$env/dir')
            .replace(
              queryParameters: {'path': path, 'offset': '$offset', 'limit': '$limit', 'hidden': '$hidden'},
            ),
        headers: _headers,
      ),
    );
    if (body is List) {
      // Older servers and the demo transport return the original complete listing.
      final names = [
        for (final e in body.cast<Map<String, dynamic>>())
          if (hidden || (e['hidden'] != true && !(e['name'] as String).startsWith('.'))) e['name'] as String,
      ];
      return (names: names.skip(offset).take(limit).toList(), total: names.length);
    }
    final page = body as Map<String, dynamic>;
    return (names: (page['names'] as List).cast<String>(), total: page['total'] as int);
  }

  /// Sub-folders of [path] in an environment (for choosing a project folder).
  Future<List<String>> envDirs(String env, String path, {Set<String>? hiddenNames}) async {
    final body = await _json(
      _http.get(
        config.http('/api/envs/$env/dir').replace(queryParameters: {'path': path}),
        headers: _headers,
      ),
    );
    final entries = (body as List).cast<Map<String, dynamic>>();
    hiddenNames?.addAll(entries.where((e) => e['hidden'] == true).map((e) => e['name'] as String));
    return [for (final e in entries) e['name'] as String];
  }

  // Settings -------------------------------------------------------------------

  /// Setup codes authorize these calls only until the server is configured.
  Map<String, dynamic>? _setup(String? code) =>
      code == null ? null : {'setup_code': code, 'setup_ticket': ?setupTicket};

  Future<Uri> startAccount(String vendor, {String? setupCode}) async {
    final body = await _json(
      _http.post(
        config.http('/api/llm/connections/account/$vendor/start'),
        headers: _headers,
        body: jsonEncode({'setup': ?_setup(setupCode)}),
      ),
    ) as Map<String, dynamic>;
    final url = Uri.parse(body['url'] as String);
    if (url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.hasPort && url.port != 443 ||
        !(vendor == 'codex'
            ? url.host == 'auth.openai.com'
            : const {'claude.ai', 'console.anthropic.com', 'platform.claude.com'}.contains(url.host))) {
      throw const FormatException('Invalid provider sign-in URL');
    }
    return url;
  }

  /// Authenticates and lists models without saving anything. [replace] names
  /// the saved connection the draft is for; [keepCredentials] reuses its
  /// secrets while its endpoint and authentication stay the same.
  Future<ConnectionDraft> checkConnection(
    LlmConnection connection, {
    String? setupCode,
    String? replace,
    bool keepCredentials = false,
  }) async => ConnectionDraft.fromJson(
    await _json(
      _http.post(
        config.http('/api/llm/connections/check'),
        headers: _headers,
        body: jsonEncode({
          'setup': ?_setup(setupCode),
          'replace': ?replace,
          if (keepCredentials) 'keep_credentials': true,
          'connection': connection.toJson(),
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Uri _providers([String suffix = '']) => config.http('/api/settings/providers$suffix');
  Future<LlmProviders> providers() async =>
      LlmProviders.fromJson(await _json(_metadata(_providers())) as Map<String, dynamic>);

  Future<LlmProviders> saveConnection(String draftId, {String? name, String? defaultModel}) async =>
      LlmProviders.fromJson(
        await _json(
          _http.post(
            _providers(),
            headers: _headers,
            body: jsonEncode({'draft_id': draftId, 'name': ?name, 'default_model': ?defaultModel}),
          ),
        ) as Map<String, dynamic>,
      );

  /// Omitted values stay as they are; an empty map clears it.
  Future<LlmProviders> updateProvider(
    String id, {
    String? name,
    String? codexVersion,
    Map<String, int>? modelInputOverrides,
    Map<String, int>? modelOutputOverrides,
    Map<String, int>? modelOverrides,
    Map<String, String>? modelEfforts,
    String? draftId,
  }) async => LlmProviders.fromJson(
    await _json(
      _http.patch(
        _providers('/$id'),
        headers: _headers,
        body: jsonEncode({
          'name': ?name,
          'model_input_overrides': ?modelInputOverrides,
          'model_output_overrides': ?modelOutputOverrides,
          'model_overrides': ?modelOverrides?.map((id, window) => MapEntry(id, {'context_window': window})),
          'model_efforts': ?modelEfforts,
          'codex_version': ?codexVersion,
          'draft_id': ?draftId,
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Future<LlmProviders> deleteProvider(String id) async => LlmProviders.fromJson(
    await _json(_http.delete(_providers('/$id'), headers: _headers)) as Map<String, dynamic>,
  );

  /// The model new chats start with, and the one a chat moves to when its
  /// provider is removed.
  Future<LlmProviders> setDefaultModel(String id, String model) async => LlmProviders.fromJson(
    await _json(
      _http.put(
        _providers('/default'),
        headers: _headers,
        body: jsonEncode({'provider': id, 'model': model}),
      ),
    ) as Map<String, dynamic>,
  );
  Future<List<String>> providerModels(String id) async =>
      (await _json(_http.get(_providers('/$id/models'), headers: _headers)) as List).cast<String>();

  Future<ModelOptions> modelOptions(String id, String model) async => ModelOptions.fromJson(
    await _json(
      _http.get(_providers('/$id/options').replace(queryParameters: {'model': model}), headers: _headers),
    ) as Map<String, dynamic>,
  );

  Future<void> resetBrowserProfile(String profile, {required bool unlink}) => _json(
    _http.post(
      config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}/reset'),
      headers: _headers,
      body: jsonEncode({'unlink': unlink}),
    ),
  );
  Future<void> deleteBrowserProfile(String profile) => _json(
    _http.delete(config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}'), headers: _headers),
  );

  /// Saves the name and description together. [previous] is the profile as it
  /// was when the edit began.
  Future<void> updateBrowserProfile(
    BrowserProfile previous, {
    required String name,
    required String description,
  }) => _json(
    _http.put(
      config.http('/api/browser/profiles/${Uri.encodeComponent(previous.id)}'),
      headers: _headers,
      body: jsonEncode({
        'name': name,
        'description': description,
        'previous_name': previous.name,
        'previous_description': previous.description,
      }),
    ),
  );
  Future<void> unlinkBrowserLogin(String profile, String id) => _json(
    _http.delete(
      config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}/logins/${Uri.encodeComponent(id)}'),
      headers: _headers,
    ),
  );
  Future<BrowserProfile> addBrowserProfile(String name, {String description = ''}) async {
    final added = await _json(
      _http.post(
        config.http('/api/browser/profiles'),
        headers: _headers,
        body: jsonEncode({'name': name, 'description': description}),
      ),
    );
    return BrowserProfile.fromJson(added as Map<String, dynamic>);
  }

  Future<List<BrowserProfile>> browserProfiles() async => [
    for (final profile in await _json(_metadata(config.http('/api/browser/profiles'))) as List)
      BrowserProfile.fromJson(profile),
  ];

  Future<List<BrowserTab>> browserTabs(String id) async =>
      (await _json(_metadata(config.http('/api/conversations/$id/browser'))) as List)
          .map((e) => BrowserTab.fromJson(e))
          .toList();
  Future<Uint8List> browserPreview(String id, String tab) async => base64Decode(
    (await _json(_metadata(config.http('/api/conversations/$id/browser/$tab'))) as Map)['jpeg_base64'],
  );
  Future<void> takeBrowser(String id, String tab) =>
      _json(_http.post(config.http('/api/conversations/$id/browser/$tab'), headers: _headers));

  Future<List<SecretInfo>> secrets() async {
    final body = await _json(_metadata(config.http('/api/vault/secrets')));
    // Older servers also return browser storage in the Vault listing.
    return (body as List)
        .cast<Map<String, dynamic>>()
        .where((e) => e['kind'] != 'browser_state')
        .map(SecretInfo.fromJson)
        .toList();
  }

  Uri _secretWrite(SecretInfo secret) => config
      .http('/api/vault/secrets/${Uri.encodeComponent(secret.id)}')
      .replace(
        queryParameters: {
          'expected_updated_at': (secret.updatedAt.millisecondsSinceEpoch ~/ 1000).toString(),
        },
      );

  Future<SecretInfo> createSecret({
    required String kind,
    required String name,
    required List<String> origins,
    required Map<String, String> fields,
  }) async => SecretInfo.fromJson(
    await _json(
      _http.post(
        config.http('/api/vault/secrets'),
        headers: _headers,
        body: jsonEncode({'kind': kind, 'name': name, 'origins': origins, 'fields': fields}),
      ),
    ) as Map<String, dynamic>,
  );

  /// A rename must never need to read or retransmit any stored value.
  Future<SecretInfo> updateSecret(
    SecretInfo secret, {
    required String name,
    List<String>? origins,
    Map<String, String>? fields,
  }) async {
    final uri = _secretWrite(secret);
    final request = fields == null && origins == null
        ? _http.patch(uri, headers: _headers, body: jsonEncode({'name': name}))
        : _http.put(
            uri,
            headers: _headers,
            body: jsonEncode({
              'kind': secret.kind,
              'name': name,
              'origins': origins ?? secret.origins,
              'fields': fields ?? <String, String>{},
            }),
          );
    return SecretInfo.fromJson(await _json(request) as Map<String, dynamic>);
  }

  Future<List<SecretUsage>> secretUsage(String id) async {
    final uri = config.http('/api/vault/secrets/${Uri.encodeComponent(id)}/usage');
    final uses = await _json(_metadata(uri)) as List;
    return [for (final use in uses) SecretUsage(use['kind'] as String, use['name'] as String)];
  }

  Future<void> removeSecret(SecretInfo secret) =>
      _json(_http.delete(_secretWrite(secret), headers: _headers));

  Uri _podPath(String id, String suffix) => config.http('/api/capsules/${Uri.encodeComponent(id)}/$suffix');
  Future<CapsuleAccess> capsuleAccess(String id) async =>
      CapsuleAccess.fromJson(await _json(_metadata(_podPath(id, 'access'))) as Map<String, dynamic>);
  Future<CapsuleAccess> saveCapsuleAccess(String id, CapsuleAccess access) async => CapsuleAccess.fromJson(
    await _json(_http.put(_podPath(id, 'access'), headers: _headers, body: jsonEncode(access.toJson())))
        as Map<String, dynamic>,
  );

  Future<List<PodVersion>> podHistory(String id) async {
    final list = await _json(_metadata(_podPath(id, 'history')));
    if (list is! List) throw const FormatException('Invalid capsule history');
    return list.map(PodVersion.fromJson).toList();
  }

  Future<PodSource> podSource(String id, int revision) async =>
      PodSource.fromJson(await _json(_metadata(_podPath(id, 'source?revision=$revision'))));
  Future<PodSummary> importPod(String sourceJson) async => PodSummary.fromJson(
    await _json(
      _http.post(config.http('/api/capsules/-/import'), headers: _headers, body: utf8.encode(sourceJson)),
    ),
  );
  Future<PodSummary> updatePodMetadata(
    PodSummary pod, {
    required String title,
    required String description,
    required String icon,
    required String color,
  }) async => PodSummary.fromJson(
    await _json(
      _http.post(
        _podPath(pod.id, 'manage'),
        headers: _headers,
        body: jsonEncode({
          'op': 'metadata',
          'revision': pod.revision,
          'generation': pod.generation,
          'title': title,
          'description': description,
          'icon': icon,
          'color': color,
        }),
      ),
    ),
  );

  Future<PodSummary?> managePod(PodSummary pod, String op, {String? title, int? sourceRevision}) async {
    final result = await _json(
      _http.post(
        _podPath(pod.id, 'manage'),
        headers: _headers,
        body: jsonEncode({
          'op': op,
          'revision': pod.revision,
          'generation': pod.generation,
          'title': ?title,
          'source_revision': ?sourceRevision,
        }),
      ),
    );
    return op == 'delete' ? null : PodSummary.fromJson(result);
  }

  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async {
    final uri = config
        .http('/api/capsules/-/library')
        .replace(
          queryParameters: id == null
              ? {'limit': '48', if (q.isNotEmpty) 'q': q, 'cursor': ?cursor}
              : {'id': id},
        );
    final data = await _json(_metadata(uri));
    final page = CapsulePage.fromJson(data);
    // Older servers ignore query parameters and return an array.
    if (id != null) return CapsulePage(page.items.where((p) => p.id == id).toList());
    if (data is List && q.isNotEmpty) {
      final term = q.toLowerCase();
      return CapsulePage(
        page.items
            .where((p) => p.title.toLowerCase().contains(term) || p.description.toLowerCase().contains(term))
            .toList(),
      );
    }
    return page;
  }

  Future<List<PodSummary>> toolCapsules() async {
    final uri = config.http('/api/capsules/-/library').replace(queryParameters: {'tools': 'true'});
    return CapsulePage.fromJson(await _json(_metadata(uri))).items;
  }

  Future<void> setPodPermissions(PodSummary pod, {required bool browser}) => _json(
    _http.put(
      _podPath(pod.id, 'permissions'),
      headers: _headers,
      body: jsonEncode({'revision': pod.revision, 'browser': browser}),
    ),
  );

  /// Starts or joins the single run for this capsule. Never resend a forced
  /// request after a lost answer; read the status instead.
  Future<RefreshStatus> refreshCapsule(String id, {required int revision, required bool force}) async =>
      RefreshStatus.fromJson(
        await _json(
          _http.post(
            _podPath(id, 'refresh'),
            headers: _headers,
            body: jsonEncode({'revision': revision, 'force': force}),
          ),
          limit: const Duration(seconds: 30),
        ),
      );

  Future<RefreshStatus> capsuleRefreshStatus(String id, int revision) async =>
      RefreshStatus.fromJson(await _json(_metadata(_podPath(id, 'refresh?revision=$revision'))));

  /// A view backend may run as long as a chat tool. Leave the server time to
  /// answer with its own timeout first.
  static const viewLimit = Duration(minutes: 10, seconds: 30);

  Future<PodBundle> podBundle(PodSummary pod) async {
    final uri = config.http('/api/capsules/${Uri.encodeComponent(pod.id)}/browser?revision=${pod.revision}');
    final bundle = PodBundle.fromJson(await _json(_metadata(uri)));
    if (bundle.revision != pod.revision) throw const FormatException('Unexpected capsule revision');
    return bundle;
  }

  Future<PodHttpOutput> podHttp(
    String id, {
    required int revision,
    int? generation,
    required PodRequest request,
    bool browser = false,
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/${browser ? 'browser' : 'http'}'),
        headers: _headers,
        body: jsonEncode({
          'revision': revision,
          'generation': generation,
          'request': request.toJson(),
          if (browser) 'stream': true,
        }),
      ),
      readOnly: request.method == 'GET',
      limit: viewLimit,
    );
    return PodHttpOutput.fromJson(data);
  }

  Future<({bool done, String chunk})> podBrowserStream(
    String id, {
    required String stream,
    required int revision,
    required int part,
    required bool cancel,
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/browser/stream'),
        headers: _headers,
        body: jsonEncode({'stream': stream, 'revision': revision, 'part': part, 'cancel': cancel}),
      ),
      readOnly: true,
      limit: viewLimit,
    );
    return switch (data) {
      {'done': bool done, 'chunk': String chunk} => (done: done, chunk: chunk),
      _ => throw const FormatException('Invalid capsule stream response'),
    };
  }

  Future<PodView> runPod(
    String id, {
    required int revision,
    int? generation,
    Map<String, String> fields = const {},
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/run'),
        headers: _headers,
        body: jsonEncode({'revision': revision, 'generation': generation, 'fields': fields}),
      ),
      readOnly: fields.isEmpty,
      limit: viewLimit,
    );
    return PodView.fromJson(data);
  }

  Future<List<String>> capsules() async =>
      (await _json(_metadata(config.http('/api/capsules'))) as List).cast<String>();
  Uri _capsule(String name, [String suffix = '']) =>
      config.http('/api/capsules/${Uri.encodeComponent(name)}$suffix');
  Future<Map<String, dynamic>> capsuleInfo(String name) async =>
      await _json(_metadata(_capsule(name))) as Map<String, dynamic>;
  Future<List<String>> capsuleTools(String name) async {
    final manifest = (await capsuleInfo(name))['manifest'];
    final tools = manifest is Map ? manifest['tools'] : null;
    return tools is Map ? tools.keys.cast<String>().toList() : [];
  }

  Future<void> saveCapsuleSources(String name, int revision, String sourceId, Map<String, String> files) =>
      _json(
        _http.put(
          _capsule(name, '/sources'),
          headers: _headers,
          body: jsonEncode({'revision': revision, 'source_id': sourceId, 'files': files}),
        ),
      );
  Future<void> resetCapsule(String name) => _json(_http.post(_capsule(name, '/reset'), headers: _headers));
  Future<void> uninstallCapsule(String name) => _json(_http.delete(_capsule(name), headers: _headers));

  Future<GalleryPage> conversationFiles(String id, {String? around, String? cursor, int? limit}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/files')
        .replace(queryParameters: {'around': ?around, 'cursor': ?cursor, 'limit': ?limit?.toString()});
    return GalleryPage.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<FileTransfer> fileDetail(String id) async => FileTransfer.fromJson(
    await _json(_metadata(config.http('/api/files/${Uri.encodeComponent(id)}'))) as Map<String, dynamic>,
  );

  Future<FileTimeline> fileTimeline() => filePage();
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) async {
    final uri = config
        .http('/api/files')
        .replace(
          queryParameters: {
            if (search.q.isNotEmpty) 'q': search.q,
            if (search.filters.isNotEmpty) 'filters': search.filters,
            if (search.deletedLabel.isNotEmpty) 'deleted_label': search.deletedLabel,
            if (summary) 'summary': 'true',
            'cursor': ?cursor,
            'limit': ?limit?.toString(),
          },
        );
    return FileTimeline.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<void> setRetention(int days) => _json(
    _http.put(config.http('/api/files/retention'), headers: _headers, body: jsonEncode({'days': days})),
  );
  Future<void> keepFile(String id, bool kept) =>
      _json(_http.put(config.http('/api/files/$id'), headers: _headers, body: jsonEncode({'kept': kept})));
  Future<void> deleteFile(String id) => _json(_http.delete(config.http('/api/files/$id'), headers: _headers));

  Future<ChatAttachment> uploadAttachment(String name, List<int> bytes) async {
    final uri = config.http('/api/attachments').replace(queryParameters: {'name': name});
    final result = await _json(
      _http.post(uri, headers: {..._headers, 'content-type': 'application/octet-stream'}, body: bytes),
    );
    return ChatAttachment.fromJson(result as Map<String, dynamic>);
  }

  Future<void> discardAttachment(String id) =>
      _json(_http.delete(config.http('/api/attachments/$id'), headers: _headers));
  // Keep credentials inside CoreApi, including when previewing media.
  Future<http.Response> fileRange({required String attachment, required int end}) async {
    final uri = config.http('/api/attachments/$attachment');
    final response = await _http.get(uri, headers: {..._headers, 'Range': 'bytes=0-$end'});
    if (response.statusCode >= 400) {
      throw ApiException(response.statusCode, currentMessages.coreDownloadFailed);
    }
    return response;
  }

  Future<Uint8List?> attachmentThumbnail(String id) async {
    if (config.backend != null) return null;
    const maxBytes = 512 * 1024;
    final abort = Completer<void>();
    final deadline = Timer(const Duration(seconds: 15), abort.complete);
    try {
      final request =
          http.AbortableRequest(
              'GET',
              config.http('/api/attachments/${Uri.encodeComponent(id)}/thumbnail'),
              abortTrigger: abort.future,
            )
            ..followRedirects = false
            ..headers.addAll(_headers);
      final response = await _http.send(request);
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (response.statusCode != 200 ||
            response.headers['content-type'] != 'image/png' ||
            data.length + chunk.length > maxBytes) {
          return null;
        }
        data.add(chunk);
      }
      final bytes = data.takeBytes();
      if (bytes.length < 33 || (response.contentLength != null && response.contentLength != bytes.length)) {
        return null;
      }
      final header = ByteData.sublistView(bytes);
      if (header.getUint32(0) != 0x89504e47 ||
          header.getUint32(4) != 0x0d0a1a0a ||
          header.getUint32(8) != 13 ||
          header.getUint32(12) != 0x49484452 ||
          header.getUint32(16) == 0 ||
          header.getUint32(16) > 320 ||
          header.getUint32(20) == 0 ||
          header.getUint32(20) > 320) {
        return null;
      }
      return bytes;
    } catch (_) {
      // Older servers and removed or unsupported files have no preview.
      return null;
    } finally {
      deadline.cancel();
    }
  }

  Future<List<int>> attachmentBytes(String id) async {
    final result = await _http.get(config.http('/api/attachments/$id'), headers: _headers);
    if (result.statusCode >= 400) throw ApiException(result.statusCode, currentMessages.coreDownloadFailed);
    return result.bodyBytes;
  }

  Future<List<SkillSummary>> skills() async {
    final body = await _json(_metadata(config.http('/api/skills')));
    return (body as List).map((e) => SkillSummary.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<SkillDetail> skill(String id) async =>
      SkillDetail.fromJson(await _json(_metadata(config.http('/api/skills/$id'))) as Map<String, dynamic>);

  Future<SkillDetail> saveSkill({
    String? revision,
    String? metadata,
    String? id,
    required String name,
    required String description,
    required String body,
    required bool enabled,
    required List<SkillFileData> files,
    List<String>? directories,
  }) async {
    final payload = jsonEncode({
      'name': name,
      'description': description,
      'body': body,
      'enabled': enabled,
      'files': [for (final f in files) f.toJson()],
      'directories': ?directories,
      'revision': ?revision,
      'metadata': ?metadata,
    });
    final req = id == null
        ? _http.post(config.http('/api/skills'), headers: _headers, body: payload)
        : _http.put(config.http('/api/skills/$id'), headers: _headers, body: payload);
    return SkillDetail.fromJson(await _json(req) as Map<String, dynamic>);
  }

  Future<void> setSkillEnabled(String id, bool enabled) => _json(
    _http.put(
      config.http('/api/skills/$id/enabled'),
      headers: _headers,
      body: jsonEncode({'enabled': enabled}),
    ),
  );

  Future<void> deleteSkill(String id) =>
      _json(_http.delete(config.http('/api/skills/$id'), headers: _headers));

  Future<SkillDetail> importSkill(List<int> zip) async => SkillDetail.fromJson(
    await _json(
      _http.post(
        config.http('/api/skills/import'),
        headers: {..._headers, 'content-type': 'application/zip'},
        body: zip,
      ),
    ) as Map<String, dynamic>,
  );

  /// The zip bytes of a skill.
  Future<List<int>> exportSkill(String id) async {
    final resp = await _http.get(config.http('/api/skills/$id/export'), headers: _headers);
    if (resp.statusCode >= 400) throw ApiException(resp.statusCode, currentMessages.coreExportFailed);
    return resp.bodyBytes;
  }

  /// `read` or `read_write`.
  Future<String> skillAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/skills')))) as Map<String, dynamic>)['access']
          as String;

  Future<void> setSkillAccess(String access) => _json(
    _http.put(config.http('/api/settings/skills'), headers: _headers, body: jsonEncode({'access': access})),
  );

  // MCP ------------------------------------------------------------------------

  Future<List<McpServerInfo>> mcpServers() async {
    final body = await _json(_metadata(config.http('/api/mcp')));
    return (body as List).map((e) => McpServerInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<McpServerInfo> mcpServer(String id) async => McpServerInfo.fromJson(
    await _json(_http.get(config.http('/api/mcp/$id'), headers: _headers)) as Map<String, dynamic>,
  );

  /// [token] goes to the vault on the server and is never returned.
  Future<McpServerInfo> addMcpServer({
    required String title,
    required String url,
    required String auth,
    String? token,
    String? secretId,
    String? header,
    String? scheme,
  }) async => McpServerInfo.fromJson(
    await _json(
      _http.post(
        config.http('/api/mcp'),
        headers: _headers,
        body: jsonEncode({
          'title': title,
          'url': url,
          'auth': auth,
          'token': ?token,
          'secret_id': ?secretId,
          'auth_header': ?header,
          'auth_scheme': ?scheme,
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> setMcpToken(String id, String token) async => McpServerInfo.fromJson(
    await _json(
      _http.put(config.http('/api/mcp/$id/token'), headers: _headers, body: jsonEncode({'token': token})),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> setMcpEnabled(String id, bool enabled) async => McpServerInfo.fromJson(
    await _json(
      _http.put(
        config.http('/api/mcp/$id/enabled'),
        headers: _headers,
        body: jsonEncode({'enabled': enabled}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> refreshMcp(String id) async => McpServerInfo.fromJson(
    await _json(_http.post(config.http('/api/mcp/$id/refresh'), headers: _headers)) as Map<String, dynamic>,
  );

  Future<void> deleteMcp(String id) => _json(_http.delete(config.http('/api/mcp/$id'), headers: _headers));

  /// The sign-in URL to open in a browser.
  Future<String> connectMcp(String id) async =>
      ((await _json(_http.post(config.http('/api/mcp/$id/connect'), headers: _headers)))
              as Map<String, dynamic>)['authorize_url']
          as String;

  /// `use` or `manage`.
  Future<String> mcpAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/mcp')))) as Map<String, dynamic>)['access']
          as String;

  Future<void> setMcpAccess(String access) => _json(
    _http.put(config.http('/api/settings/mcp'), headers: _headers, body: jsonEncode({'access': access})),
  );

  // Policy ---------------------------------------------------------------------

  Future<ToolPolicy> policy() async => ToolPolicy.fromJson(
    await _json(_metadata(config.http('/api/settings/policy'))) as Map<String, dynamic>,
  );

  Future<List<PolicyTool>> policyTools() async => [
    for (final t in await _json(_metadata(config.http('/api/settings/policy/tools'))) as List)
      PolicyTool.fromJson(t as Map<String, dynamic>),
  ];

  Future<ToolPolicy> savePolicy(ToolPolicy p) async => ToolPolicy.fromJson(
    await _json(
      _http.put(config.http('/api/settings/policy'), headers: _headers, body: jsonEncode(p.toJson())),
    ) as Map<String, dynamic>,
  );

  // Environments ---------------------------------------------------------------

  Future<List<EnvInfo>> envs() async {
    final body = await _json(_metadata(config.http('/api/envs')));
    return (body as List).map((e) => EnvInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<LocalMcpConfig> envMcp(String env) async => LocalMcpConfig.fromJson(
    await _json(_http.get(config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'), headers: _headers))
        as Map<String, dynamic>,
  );

  /// Changed or refreshed servers are started and tested before saving.
  /// [allowErrors] keeps a failing changed server with its error instead of rejecting.
  Future<LocalMcpConfig> updateEnvMcp(
    String env, {
    Map<String, dynamic> set = const {},
    List<String> remove = const [],
    List<String> refresh = const [],
    bool allowErrors = false,
  }) async => LocalMcpConfig.fromJson(
    await _json(
      _http
          .patch(
            config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'),
            headers: _headers,
            body: jsonEncode({'set': set, 'remove': remove, 'refresh': refresh, 'allow_errors': allowErrors}),
          )
          // Each tested server may take up to 15 seconds.
          .timeout(Duration(seconds: 45 + 15 * ((set.length + refresh.length + 3) ~/ 4))),
    ) as Map<String, dynamic>,
  );

  /// Never downgrade to a normal set: older environments would run the command.
  Future<LocalMcpConfig> saveDisabledMcp(
    String env, {
    required Map<String, dynamic> set,
    List<String> remove = const [],
  }) async {
    if (set.isEmpty || set.values.any((v) => v is! Map || v['enabled'] != false)) {
      throw ArgumentError('Disabled entries required');
    }
    final saved = LocalMcpConfig.fromJson(
      await _json(
        _http
            .patch(
              config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'),
              headers: _headers,
              body: jsonEncode({
                'save_disabled': {'set': set, 'remove': remove},
              }),
            )
            .timeout(const Duration(seconds: 45)),
      ) as Map<String, dynamic>,
    );
    if (!saved.supportsDisabledSave ||
        remove.any(saved.servers.containsKey) ||
        set.entries.any(
          (entry) => !const DeepCollectionEquality().equals(saved.servers[entry.key], entry.value),
        )) {
      throw const ApiException(409, 'Disabled configuration was not confirmed');
    }
    return saved;
  }

  Future<String> envHome(String name) async =>
      await _json(_http.get(config.http('/api/envs/$name/home'), headers: _headers)) as String;

  Future<CreatedEnv> createEnv({required String name, WslOrigin? wsl}) async {
    final body = await _json(
      _http.post(
        config.http('/api/envs'),
        headers: _headers,
        body: jsonEncode({'name': name, if (wsl != null) 'wsl': wsl.toJson()}),
      ),
    ) as Map<String, dynamic>;
    return CreatedEnv(EnvInfo.fromJson(body['env'] as Map<String, dynamic>), body['pairing_token'] as String);
  }

  Future<EnvInfo> setEnvDetails(String name, String displayName, String description) async =>
      EnvInfo.fromJson(
        await _json(
          _http.put(
            config.http('/api/envs/$name'),
            headers: _headers,
            body: jsonEncode({'display_name': displayName, 'description': description}),
          ),
        ) as Map<String, dynamic>,
      );

  Future<EnvInfo> setEnvEnabled(String name, bool enabled) async => EnvInfo.fromJson(
    await _json(
      _http.put(
        config.http('/api/envs/$name/enabled'),
        headers: _headers,
        body: jsonEncode({'enabled': enabled}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<void> deleteEnv(String name) =>
      _json(_http.delete(config.http('/api/envs/$name'), headers: _headers));

  Future<Object?> _json(Future<http.Response> request, {bool readOnly = false, Duration? limit}) async {
    try {
      final result = await _decode(
        request,
        readOnly: readOnly,
        limit: limit ?? (readOnly ? const Duration(seconds: 15) : null),
      );
      onSuccess?.call();
      return result;
    } on ApiException catch (e) {
      if (e.connectionFailure) onFailure?.call(e);
      rethrow;
    }
  }

  Future<Object?> _decode(
    Future<http.Response> request, {
    required bool readOnly,
    required Duration? limit,
  }) async {
    final http.Response resp;
    try {
      resp = await (limit == null ? request : request.timeout(limit));
    } catch (e) {
      throw ApiException(0, currentMessages.errorServerUnreachable(e.toString()));
    }
    if (resp.statusCode >= 400) {
      var message = 'HTTP ${resp.statusCode}';
      String? code;
      try {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        message = body['error'] as String;
        code = body['code'] as String?;
      } catch (_) {}
      throw ApiException(
        resp.statusCode,
        currentMessages.serverError(message),
        expired: code == null && resp.statusCode == 401 && message == 'session expired; sign in again',
        code: code,
      );
    }
    final sent = resp.request;
    if (!readOnly && sent != null && const {'POST', 'PUT', 'PATCH', 'DELETE'}.contains(sent.method)) {
      onMutation?.call(sent.url);
    }
    if (resp.body.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(resp.bodyBytes));
    } on FormatException {
      throw ApiException(0, currentMessages.coreTheServerDidNotAnswerLikeAn);
    }
  }
}

// ---------------------------------------------------------------------------
// Chat (mirrors proto::client::{CoreToClient, TranscriptItem, ConversationSummary})

class ArchiveList {
  ArchiveList(this.days, this.conversations, this.nextCursor);

  ArchiveList.fromJson(Map<String, dynamic> j)
    : days = j['days'] as int,
      nextCursor = j['next_cursor'] as String?,
      conversations = [
        for (final row in j['conversations'] as List)
          ArchivedConversation.fromJson(row as Map<String, dynamic>),
      ];

  final int days;
  final List<ArchivedConversation> conversations;
  final String? nextCursor;
}

class ArchivedConversation {
  ArchivedConversation.fromJson(Map<String, dynamic> j)
    : conversation = ConversationSummary.fromJson(j['conversation'] as Map<String, dynamic>),
      projectName = j['project_name'] as String?,
      archivedAt = j['archived_at'] as int;

  final ConversationSummary conversation;
  final int archivedAt;
  final String? projectName;
}

class SearchPage {
  const SearchPage({required this.items, required this.more});
  SearchPage.fromJson(Map<String, dynamic> j)
    : items = [for (final item in j['items'] as List) SearchHit.fromJson(item)],
      more = List<String>.from(j['more'] as List);

  final List<SearchHit> items;
  final List<String> more;
}

class SearchHit {
  const SearchHit({
    required this.kind,
    required this.id,
    required this.title,
    this.detail = '',
    this.snippet = '',
    this.project,
    this.index,
    this.count = 0,
  });
  SearchHit.fromJson(Map<String, dynamic> j)
    : this(
        kind: j['kind'] as String,
        id: j['id'] as String,
        title: j['title'] as String,
        detail: j['detail'] as String? ?? '',
        snippet: j['snippet'] as String? ?? '',
        project: j['project'] as String?,
        index: j['index'] as int?,
        count: j['count'] as int? ?? 0,
      );

  final String kind, id, title, detail, snippet;
  final String? project;
  final int? index;
  final int count;
}

class ConversationPage {
  ConversationPage.fromJson(Map<String, dynamic> j)
    : main = j['main'] == null ? null : ConversationSummary.fromJson(j['main']),
      items = [for (final item in j['items'] as List) ConversationSummary.fromJson(item)],
      nextCursor = j['next_cursor'] as String?;

  final ConversationSummary? main;
  final List<ConversationSummary> items;
  final String? nextCursor;
}

class ConversationSummary {
  final bool isMain;
  ConversationSummary.fromJson(Map<String, dynamic> j)
    : isMain = j['is_main'] as bool? ?? false,
      id = j['id'] as String,
      title = j['title'] as String,
      createdAt = DateTime.fromMillisecondsSinceEpoch((j['created_at'] as int) * 1000),
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
      project = j['project'] as String?;

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// The project it belongs to; null for a global conversation.
  final String? project;
}

/// Chat projections omit task text, activity, response and result. Use
/// [CoreApi.watchSubagent] to inspect active or historical runs.
class SubagentRun {
  SubagentRun.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      batch = j['batch'] as String,
      model = j['model'] as String,
      status = j['status'] as String,
      steps = j['steps'] as int,
      inputTokens = j['usage']?['input'] as int? ?? 0,
      outputTokens = j['usage']?['output'] as int? ?? 0,
      estimated = j['usage']?['estimated'] as bool? ?? false,
      startedAt = j['started_at'] as int,
      finishedAt = j['finished_at'] as int?,
      response = j['response'] as String? ?? '',
      result = j['result'] as String?,
      activity = (j['activity'] as List).cast<Map<String, dynamic>>(),
      agentId = j['agent_id'] as String?,
      agent = j['task']['agent'] as String,
      title = j['task']['title'] as String,
      task = j['task']['task'] as String;
  final String id, batch, model, status, agent, title, task;
  final String? agentId;
  final int steps, startedAt, inputTokens, outputTokens;
  final bool estimated;
  final int? finishedAt;
  final String response;
  final String? result;
  final List<Map<String, dynamic>> activity;
  // Older histories contain only tool calls and a terminal result.
  int responseOffset(int index) =>
      ((activity[index]['response_offset'] as int?) ?? 0).clamp(0, response.length);
  bool get active => const {'queued', 'running', 'waiting_for_approval'}.contains(status);
}

typedef ScheduleJson = Map<String, dynamic>;

class ScheduleIndex {
  ScheduleIndex(this.enabled, this.access, this.tasks, this.nextCursor);
  final String? nextCursor;
  ScheduleIndex.fromJson(ScheduleJson j)
    : nextCursor = j['next_cursor'] as String?,
      enabled = j['settings']['enabled'] as bool,
      access = j['settings']['access'] as String,
      tasks = (j['tasks'] as List).cast<ScheduleJson>().map(ScheduledTask.fromJson).toList();
  final bool enabled;
  final String access;
  final List<ScheduledTask> tasks;
}

class ScheduledTask {
  ScheduledTask.fromJson(ScheduleJson j)
    : id = j['id'] as String,
      revision = j['revision'] as int,
      definition = j['definition'] as ScheduleJson,
      state = j['state'] as String,
      next = j['next_at'] as int,
      last = j['last_state'] as String?,
      unread = j['unread'] as int;
  final String id, state;
  final String? last;
  final int revision, next, unread;
  final ScheduleJson definition;
  String get name => definition['name'] as String;
  ScheduleJson get trigger => definition['trigger'] as ScheduleJson;
  ScheduleJson get action => definition['action'] as ScheduleJson;
}

class ScheduleRun {
  final int sequence;
  ScheduleRun.fromJson(ScheduleJson j)
    : sequence = j['sequence'] as int,
      id = j['id'] as String,
      state = j['state'] as String,
      result = j['result'] as String,
      at = j['scheduled_at'] as int,
      manual = j['manual'] as bool,
      conversation = j['conversation'] as String?,
      started = j['started_at'] as int?,
      finished = j['finished_at'] as int?;
  final String id, state, result;
  final int at;
  final bool manual;
  final String? conversation;
  final int? started, finished;
}

class Note {
  Note.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      project = j['project_id'] as String?,
      title = j['title'] as String,
      content = (j['content'] ?? j['excerpt']) as String,
      revision = j['revision'] as int?;
  final String id, title, content;
  final String? project;
  final int? revision;
}

class ProjectPage {
  // Servers predating pagination ignore the query and return the full array.
  ProjectPage.fromJson(dynamic body)
    : items = [for (final item in (body is List ? body : body['items'] as List)) Project.fromJson(item)],
      nextCursor = body is List ? null : body['next_cursor'] as String?;

  final List<Project> items;
  final String? nextCursor;
}

/// A folder in an environment (mirrors `proto::client::Project`).
class Project {
  Project.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      env = j['env'] as String,
      path = j['path'] as String;

  final String id;
  final String name;
  final String env;
  final String path;
}

/// [itemStart] counts preceding raw entries, not rendered rows. [turnStart]
/// counts preceding users, including the prompt of a split first turn.
class TranscriptPage {
  const TranscriptPage(this.items, {this.itemStart = 0, this.turnStart = 0});

  TranscriptPage.fromJson(Map<String, dynamic> j)
    : items = [for (final item in j['items'] as List) TranscriptItem.fromJson(item)],
      itemStart = j['item_start'] as int,
      turnStart = j['turn_start'] as int;

  final List<TranscriptItem> items;
  final int itemStart, turnStart;
  int get end => items.fold(itemStart, (n, item) => n + (item is ToolGroupItem ? item.count : 1));
}

/// One stored transcript entry.
sealed class TranscriptItem {
  const TranscriptItem();

  static TranscriptItem fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'user' => UserItem(
      j['text'] as String,
      attachments: (j['attachments'] as List? ?? const [])
          .map((a) => ChatAttachment.fromJson(a as Map<String, dynamic>))
          .toList(),
      route: j['route'] == null ? null : TurnModel.fromJson(j['route'] as Map<String, dynamic>),
    ),
    'compacted' => CompactItem(Checkpoint.fromJson(j['checkpoint'])),
    'thought' => ThoughtItem(j['seconds'] as int),
    'summary' => SummaryItem(j['id'] as String, j['text'] as String),
    'assistant' => AssistantItem(j['text'] as String, usageCalls: _usageCalls(j), usageTotal: _usageTotal(j)),
    'subagent' => SubagentItem(SubagentRun.fromJson(j['run'] as Map<String, dynamic>)),
    'tool_group' => ToolGroupItem(
      j['id'] as String,
      j['start'] as int,
      j['count'] as int,
      j['tools'] as int? ?? j['count'] as int,
    ),
    'tool' => ToolItem(
      j['id'] as String,
      j['name'] as String,
      j['arguments'],
      ok: j['ok'] as bool?,
      output: j['output'] as String?,
      startedAt: _unixSeconds(j['started_at']),
    ),
    'request' => RequestItem(
      j['id'] as String,
      AgentRequest.fromJson(j['request'] as Map<String, dynamic>),
      RequestState.fromJson(j['state'] as Map<String, dynamic>),
    ),
    'assistant_attachment' => AssistantAttachmentItem(
      ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
    ),
    'image' => ImageItem(j['mime'] as String, j['data'] as String, _imageRatio(j['size'])),
    _ => ErrorItem(j['message'] as String? ?? currentMessages.errorUnknownItem(j['type'].toString())),
  };
}

/// The model a turn used. A conversation keeps it for later turns.
class TurnModel {
  const TurnModel(this.provider, this.model, {this.contextWindow, this.agentId, this.effort});
  final String? effort;
  final String? agentId;
  final int? contextWindow;
  TurnModel.fromJson(Map<String, dynamic> j)
    : provider = j['provider'] as String,
      model = j['model'] as String,
      agentId = j['agent_id'] as String?,
      effort = j['effort'] as String?,
      contextWindow = j['context_window'] as int?;
  final String provider, model;
}

/// A model chosen for a conversation. Sent only when the user changes it;
/// otherwise the server keeps the conversation's model.
class ModelSelection {
  const ModelSelection(
    String this.provider,
    String this.model, {
    this.contextWindow,
    this.agentId,
    this.effort,
  });

  /// Let the server resolve this profile's model, including its system fallback.
  const ModelSelection.agent(String this.agentId)
    : provider = null,
      model = null,
      contextWindow = null,
      effort = null;

  /// A thinking level in the provider's vocabulary. Null inherits.
  final String? effort;
  final String? provider, model, agentId;
  final int? contextWindow;
  Map<String, dynamic> toJson() => {
    'mode': provider == null ? 'agent' : 'pinned',
    'agent_id': ?agentId,
    'provider': ?provider,
    'model': ?model,
    'context_window': ?contextWindow,
    'effort': ?effort,
  };

  /// The conversation's model: the route of its last message.
  static ModelSelection? restore(List<TranscriptItem> items, {TurnModel? latestRoute}) {
    final route = latestRoute ?? items.reversed.whereType<UserItem>().firstOrNull?.route;
    return route == null
        ? null
        : ModelSelection(
            route.provider,
            route.model,
            contextWindow: route.contextWindow,
            agentId: route.agentId,
            effort: route.effort,
          );
  }
}

class GalleryPage {
  const GalleryPage(this.items, this.start, this.total, {this.previousCursor, this.nextCursor});
  final List<ChatAttachment> items;
  final int start, total;
  final String? previousCursor, nextCursor;
  factory GalleryPage.fromJson(Map<String, dynamic> j) => GalleryPage(
    [for (final item in j['items'] as List) ChatAttachment.fromJson(item as Map<String, dynamic>)],
    j['start'] as int,
    j['total'] as int,
    previousCursor: j['previous_cursor'] as String?,
    nextCursor: j['next_cursor'] as String?,
  );
}

class FileQuery {
  const FileQuery({this.q = '', this.filters = '', this.deletedLabel = ''});
  final String q, filters, deletedLabel;
  bool get empty => q.isEmpty && filters.isEmpty;
}

class FileTimeline {
  const FileTimeline(this.days, this.count, this.bytes, this.transfers, {this.matches, this.nextCursor});
  final int? matches;
  final String? nextCursor;
  FileTimeline append(FileTimeline page) => FileTimeline(
    days,
    count,
    bytes,
    [...transfers, ...page.transfers],
    matches: matches,
    nextCursor: page.nextCursor,
  );
  factory FileTimeline.fromJson(Map<String, dynamic> j) => FileTimeline(
    j['days'] as int,
    j['count'] as int,
    j['bytes'] as int,
    [for (final t in j['transfers'] as List) FileTransfer.fromJson(t as Map<String, dynamic>)],
    matches: j['matches'] as int?,
    nextCursor: j['next_cursor'] as String?,
  );
  final int days, count, bytes;
  final List<FileTransfer> transfers;
}

class FileTransfer {
  final String? transferId;
  FileTransfer.fromJson(Map<String, dynamic> j)
    : transferId = j['transfer_id'] as String?,
      file = ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
      conversation = j['conversation'] as String,
      title = j['title'] as String?,
      received = j['received'] as bool,
      kept = j['kept'] as bool,
      sentAt = DateTime.fromMillisecondsSinceEpoch((j['sent_at'] as int) * 1000),
      expiresAt = j['expires_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((j['expires_at'] as int) * 1000);
  final ChatAttachment file;
  final String conversation;
  final String? title;
  final bool received, kept;
  final DateTime sentAt;
  final DateTime? expiresAt;
}

class ChatAttachment {
  const ChatAttachment(this.id, this.name, this.mime, this.size, this.width, this.height, [this.removal])
    : isReference = false;

  // Draft-only provenance. Never mutate a transcript entry or treat it as a pending upload.
  ChatAttachment.reference(ChatAttachment file)
    : id = file.id,
      name = file.name,
      mime = file.mime,
      size = file.size,
      width = file.width,
      height = file.height,
      removal = file.removal,
      isReference = true;
  final bool isReference;
  final String? removal;
  factory ChatAttachment.fromJson(Map<String, dynamic> j) => ChatAttachment(
    j['id'] as String,
    j['name'] as String,
    j['mime'] as String,
    j['size'] as int,
    j['width'] as int?,
    j['height'] as int?,
    j['removal'] as String?,
  );
  final String id, name, mime;
  final int size;
  final int? width, height;
  bool get isImage => width != null;
}

class UserItem extends TranscriptItem {
  const UserItem(this.text, {this.route, this.attachments = const []});
  final List<ChatAttachment> attachments;
  final TurnModel? route;
  final String text;
}

class ThoughtItem extends TranscriptItem {
  const ThoughtItem(this.seconds);
  final int seconds;
}

class SummaryItem extends TranscriptItem {
  const SummaryItem(this.id, this.text);
  final String id;
  final String text;
}

class AssistantAttachmentItem extends TranscriptItem {
  const AssistantAttachmentItem(this.file);
  final ChatAttachment file;
}

/// Provider-reported counters. Omitted values are not measured zeroes.
class ResponseUsageCall {
  const ResponseUsageCall({
    required this.model,
    this.input,
    this.output,
    this.cacheRead,
    this.cacheCreation,
    this.reasoning,
  });

  final String model;
  final int? input, output, cacheRead, cacheCreation, reasoning;

  ResponseUsageCall.fromJson(Map<String, dynamic> j)
    : model = j['model'] as String,
      input = j['input'] as int?,
      output = j['output'] as int?,
      cacheRead = j['cache_read'] as int?,
      cacheCreation = j['cache_creation'] as int?,
      reasoning = j['reasoning'] as int?;
}

List<ResponseUsageCall> _usageCalls(Map<String, dynamic> j) => [
  for (final call in j['usage_calls'] as List? ?? const [])
    ResponseUsageCall.fromJson(call as Map<String, dynamic>),
];

/// Immutable prefix through this reply, independent of the loaded transcript page.
class ResponseUsageTotal {
  const ResponseUsageTotal({
    required this.responses,
    this.input,
    this.output,
    this.cacheRead,
    this.cacheCreation,
    this.reasoning,
    this.pairedInput = 0,
    this.pairedRead = 0,
    this.partial = false,
  });

  final int responses, pairedInput, pairedRead;
  final int? input, output, cacheRead, cacheCreation, reasoning;
  final bool partial;

  ResponseUsageTotal.fromJson(Map<String, dynamic> j)
    : responses = j['responses'] as int,
      input = j['input'] as int?,
      output = j['output'] as int?,
      cacheRead = j['cache_read'] as int?,
      cacheCreation = j['cache_creation'] as int?,
      reasoning = j['reasoning'] as int?,
      pairedInput = j['paired_input'] as int,
      pairedRead = j['paired_read'] as int,
      partial = j['partial'] as bool;
}

ResponseUsageTotal? _usageTotal(Map<String, dynamic> j) =>
    j['usage_total'] == null ? null : ResponseUsageTotal.fromJson(j['usage_total'] as Map<String, dynamic>);

class AssistantItem extends TranscriptItem {
  const AssistantItem(this.text, {this.usageCalls = const [], this.usageTotal});
  final List<ResponseUsageCall> usageCalls;
  final ResponseUsageTotal? usageTotal;
  final String text;
}

class SubagentItem extends TranscriptItem {
  const SubagentItem(this.run);
  final SubagentRun run;
}

/// A contiguous range in the original transcript, not a new stored entry.
class ToolGroupItem extends TranscriptItem {
  const ToolGroupItem(this.id, this.start, this.count, this.tools);
  final String id;
  final int start, count, tools;
}

class ToolItem extends TranscriptItem {
  const ToolItem(this.id, this.name, this.arguments, {this.ok, this.output, this.startedAt});
  final String id;
  final String name;
  final Object? arguments;
  final bool? ok;
  final String? output;

  /// When this call started. Null in transcripts from older servers.
  final DateTime? startedAt;
}

DateTime? _unixSeconds(Object? seconds) =>
    seconds is int ? DateTime.fromMillisecondsSinceEpoch(seconds * 1000) : null;

double? _imageRatio(Object? size) => switch (size) {
  [int w, int h] when w > 0 && h > 0 => w / h,
  _ => null,
};

/// An image for the user (a browser screenshot), base64.
class ImageItem extends TranscriptItem {
  const ImageItem(this.mime, this.data, [this.ratio]);
  final double? ratio;
  final String mime;
  final String data;
}

class ErrorItem extends TranscriptItem {
  const ErrorItem(this.message);
  final String message;
}

/// A request from the agent that waits for the user (mirrors
/// `proto::client::{RequestKind, RequestState}`).
class RequestItem extends TranscriptItem {
  const RequestItem(this.id, this.request, this.state);
  final String id;
  final AgentRequest request;
  final RequestState state;
}

sealed class AgentRequest {
  const AgentRequest();

  static AgentRequest fromJson(Map<String, dynamic> j) => switch (j['kind']) {
    'approval' => ApprovalRequest(
      tool: j['tool'] as String,
      arguments: j['arguments'],
      summary: j['summary'] as String,
      rememberChat: j['remember_chat'] == true,
      rememberService: j['remember_service'] == true,
      rememberTool: j['remember_tool'] == true,
      subject: switch (j['subject']) {
        {'kind': 'agent', 'id': final String id, 'name': final String name} => ApprovalSubject(
          id,
          agentName: name,
        ),
        {'kind': 'capsule', 'id': final String id} => ApprovalSubject(id),
        _ => null,
      },
      action: j['action'] as String?,
    ),
    'choice' => ChoiceRequest(
      question: j['question'] as String,
      options: (j['options'] as List).cast<String>(),
    ),
    'questions' => QuestionsRequest([
      for (final q in (j['questions'] as List).cast<Map<String, dynamic>>())
        Question(
          question: q['question'] as String,
          options: ((q['options'] as List?) ?? const []).cast<String>(),
          multiple: q['multiple'] == true,
          other: q['other'] == true,
        ),
    ]),
    'mcp_form' => McpFormRequest(
      server: j['server'] as String,
      message: j['message'] as String,
      fields: [
        for (final f in j['fields'] as List)
          FormFieldSpec(
            name: (f as Map<String, dynamic>)['name'] as String,
            label: f['label'] as String,
            description: f['description'] as String?,
            kind: f['kind'] as String,
            required: f['required'] as bool? ?? false,
            options: [
              for (final o in (f['options'] as List? ?? const [])) ((o as List)[0] as String, o[1] as String),
            ],
            defaultValue: f['default'],
          ),
      ],
    ),
    'mcp_link' => McpLinkRequest(
      server: j['server'] as String,
      message: j['message'] as String,
      url: j['url'] as String,
    ),
    'mcp_connect' => McpConnectRequest(
      server: j['server'] as String,
      title: j['title'] as String,
      url: j['url'] as String,
      auth: j['auth'] as String,
    ),
    'browser_help' => BrowserHelpRequest(
      j['conversation'] as String,
      browserOrigin(j['origin']),
      (j['public_key'] as List).cast<int>(),
    ),
    'verification' => VerificationRequest(j['origin'] as String, (j['public_key'] as List).cast<int>()),
    'account_choice' => AccountChoiceRequest(
      origin: j['origin'] as String,
      accounts: (j['accounts'] as List).cast<String>(),
    ),
    'credential' => CredentialRequest(
      name: j['name'] as String,
      origins: _origins(j),
      secretKind: j['secret_kind'] as String,
      signIn: j['sign_in'] as bool,
      fields: [
        for (final f in j['fields'] as List)
          CredentialField(
            name: (f as Map<String, dynamic>)['name'] as String,
            label: f['label'] as String,
            secret: f['secret'] as bool? ?? false,
            optional: f['optional'] as bool? ?? false,
          ),
      ],
    ),
    final kind => UnknownRequest(kind as String? ?? '?'),
  };
}

class ApprovalSubject {
  const ApprovalSubject(this.id, {this.agentName});
  final String id;
  final String? agentName;
}

class ApprovalRequest extends AgentRequest {
  const ApprovalRequest({
    required this.tool,
    required this.arguments,
    required this.summary,
    this.rememberChat = false,
    this.rememberService = false,
    this.rememberTool = false,
    this.subject,
    this.action,
  });
  final bool rememberChat, rememberService, rememberTool;
  final ApprovalSubject? subject;
  final String? action;
  final String tool;
  final Object? arguments;
  final String summary;
}

/// A field of an MCP form request (mirrors `proto::client::FormField`).
class FormFieldSpec {
  const FormFieldSpec({
    required this.name,
    required this.label,
    required this.description,
    required this.kind,
    required this.required,
    required this.options,
    required this.defaultValue,
  });
  final String name;
  final String label;
  final String? description;

  /// `string`, `number`, `integer`, `boolean`, `choice` or `multi_choice`.
  final String kind;
  final bool required;

  /// (value, label)
  final List<(String, String)> options;
  final Object? defaultValue;
}

class McpFormRequest extends AgentRequest {
  const McpFormRequest({required this.server, required this.message, required this.fields});
  final String server;
  final String message;
  final List<FormFieldSpec> fields;
}

class McpLinkRequest extends AgentRequest {
  const McpLinkRequest({required this.server, required this.message, required this.url});
  final String server;
  final String message;
  final String url;
}

class McpConnectRequest extends AgentRequest {
  const McpConnectRequest({required this.server, required this.title, required this.url, required this.auth});
  final String server;
  final String title;
  final String url;

  /// `none`, `token` or `oauth`.
  final String auth;
}

class ChoiceRequest extends AgentRequest {
  const ChoiceRequest({required this.question, required this.options});
  final String question;
  final List<String> options;
}

/// One question of a [QuestionsRequest].
class Question {
  const Question({
    required this.question,
    this.options = const [],
    this.multiple = false,
    this.other = false,
  });
  final String question;
  final List<String> options;

  /// Several options may be selected.
  final bool multiple;

  /// The user may type an answer of their own.
  final bool other;
}

/// The answer to one [Question]; nothing selected and no text skips it.
class QuestionAnswer {
  const QuestionAnswer({this.selected = const [], this.other});
  factory QuestionAnswer.fromJson(Map<String, dynamic> j) => QuestionAnswer(
    selected: ((j['selected'] as List?) ?? const []).cast<int>(),
    other: j['other'] as String?,
  );
  final List<int> selected;
  final String? other;
  bool get skipped => selected.isEmpty && (other == null || other!.isEmpty);
  Map<String, Object?> toJson() => {'selected': selected, if (other != null) 'other': other};
}

/// Several questions in one card, answered together.
class QuestionsRequest extends AgentRequest {
  const QuestionsRequest(this.questions);
  final List<Question> questions;
}

class CredentialField {
  const CredentialField({
    required this.name,
    required this.label,
    required this.secret,
    required this.optional,
  });
  final String name;
  final String label;
  final bool secret;
  final bool optional;
}

class BrowserHelpRequest extends AgentRequest {
  const BrowserHelpRequest(this.conversation, this.origin, this.publicKey);
  final String conversation, origin;
  final List<int> publicKey;
}

/// A one-time code for a field the agent picked. The agent says in the chat
/// which code it is.
class VerificationRequest extends AgentRequest {
  const VerificationRequest(this.origin, this.publicKey);
  final String origin;
  final List<int> publicKey;
}

/// Several saved sign-ins fit the page. Answered like a choice.
class AccountChoiceRequest extends AgentRequest {
  const AccountChoiceRequest({required this.origin, required this.accounts});
  final String origin;
  final List<String> accounts;
}

class CredentialRequest extends AgentRequest {
  const CredentialRequest({
    required this.name,
    required this.origins,
    required this.secretKind,
    required this.signIn,
    required this.fields,
  });
  final String name;
  final List<String> origins;

  /// `login` or `api_token`.
  final String secretKind;
  final bool signIn;
  final List<CredentialField> fields;
}

/// A request kind this client does not know yet; shown as text.
class UnknownRequest extends AgentRequest {
  const UnknownRequest(this.kind);
  final String kind;
}

sealed class RequestState {
  const RequestState();

  static RequestState fromJson(Map<String, dynamic> j) => switch (j['state']) {
    'pending' => const RequestPending(),
    'approved' => const RequestApproved(),
    'denied' => const RequestDenied(),
    'chosen' => RequestChosen(j['option'] as int),
    'replied' => RequestReplied([
      for (final a in (j['answers'] as List).cast<Map<String, dynamic>>()) QuestionAnswer.fromJson(a),
    ]),
    'stored' => RequestStored(j['secret'] as String),
    'connected' => const RequestConnected(),
    'connection_failed' => const RequestConnectionFailed(),
    'answered' => const RequestAnswered(),
    'dismissed' => const RequestDismissed(),
    _ => const RequestCancelled(),
  };
}

class RequestPending extends RequestState {
  const RequestPending();
}

class RequestApproved extends RequestState {
  const RequestApproved();
}

class RequestDenied extends RequestState {
  const RequestDenied();
}

class RequestChosen extends RequestState {
  const RequestChosen(this.option);
  final int option;
}

class RequestReplied extends RequestState {
  const RequestReplied(this.answers);
  final List<QuestionAnswer> answers;
}

class RequestStored extends RequestState {
  const RequestStored(this.secret);
  final String secret;
}

class RequestConnected extends RequestState {
  const RequestConnected();
}

class RequestConnectionFailed extends RequestState {
  const RequestConnectionFailed();
}

class RequestAnswered extends RequestState {
  const RequestAnswered();
}

class RequestDismissed extends RequestState {
  const RequestDismissed();
}

class RequestCancelled extends RequestState {
  const RequestCancelled();
}

/// Events sent by core on the chat socket.
class Checkpoint {
  Checkpoint.fromJson(Map<String, dynamic> j)
    : summary = j['summary'],
      model = j['model'],
      before = j['before'],
      after = j['after'],
      coveredUntil = j['covered_until'],
      createdAt = j['created_at'],
      trigger = j['trigger'];
  final String summary, model, trigger;
  final int before, after, coveredUntil, createdAt;
}

class CompactItem extends TranscriptItem {
  CompactItem(this.checkpoint);
  final Checkpoint checkpoint;
}

class Compacted extends CoreEvent {
  Compacted(this.checkpoint);
  final Checkpoint checkpoint;
}

class CommandResult extends CoreEvent {
  CommandResult(this.text);
  final String text;
}

/// Where a context window comes from (`WindowSource` in crates/proto).
enum WindowSource { configured, provider, known, fallback }

class ContextChanged extends CoreEvent {
  const ContextChanged();
}

class ContextUsage extends CoreEvent {
  ContextUsage.fromJson(Map<String, dynamic> j, {this.id, this.revision, this.requestId})
    : model = j['model'],
      window = j['window'],
      windowSource = WindowSource.values.asNameMap()[j['window_source']] ?? WindowSource.fallback,
      fixed = j['fixed'],
      history = j['history'],
      budget = j['budget'],
      summary = j['summary'],
      compactAt = j['compact_at'] as int? ?? 0,
      measured = j['measured'] as bool? ?? false;
  final String model;
  final String? id;
  final int? revision, requestId;
  final int window, fixed, history, budget, summary, compactAt;
  final WindowSource windowSource;

  /// The provider counted the latest request; otherwise every number is a
  /// local estimate.
  final bool measured;

  /// Tokens of the next request.
  int get used => fixed + history;
  double get fraction => window > 0 ? (used / window).clamp(0, 1).toDouble() : 0;
  int get percent => (fraction * 100).round();
}

enum GoalStatus { active, paused, blocked, completed }

enum GoalAction {
  pause,
  resume,
  clear;

  static GoalAction? parse(String args) => values.where((a) => a.name == args.trim()).firstOrNull;
}

class Goal {
  const Goal({
    required this.objective,
    required this.status,
    required this.continuations,
    required this.createdAt,
    this.id,
    this.reason,
  });
  final String? id;
  final String objective;
  final GoalStatus status;
  final int continuations, createdAt;
  final String? reason;

  Map<String, dynamic> toJson() => {
    'id': ?id,
    'objective': objective,
    'status': status.name,
    'continuations': continuations,
    'created_at': createdAt,
    'reason': reason,
  };

  static Goal? fromJson(Map<String, dynamic>? json) => json == null
      ? null
      : Goal(
          id: json['id'],
          objective: json['objective'],
          status: GoalStatus.values.byName(json['status']),
          continuations: json['continuations'],
          createdAt: json['created_at'],
          reason: json['reason'],
        );
}

class GoalChanged extends CoreEvent {
  const GoalChanged(this.goal);
  final Goal? goal;
}

enum ChatCommand {
  compact,
  help,
  resume,
  goal;

  Map<String, dynamic> toJson(String args, {Goal? replaceGoal}) {
    if (this == goal) {
      final action = GoalAction.parse(args);
      if (action != null) return {'name': 'goal_${action.name}'};
      return {'name': name, 'objective': args.trim(), 'replace_goal': ?replaceGoal?.toJson()};
    }
    return {'name': name, if (this == compact) 'instructions': args};
  }
}

enum QueueAction { beginEdit, cancelEdit, remove, edit, move, steer, pause, resume }

Map<String, dynamic> _attachmentFields(List<ChatAttachment> files) {
  final refs = [
    for (final file in files)
      if (file.isReference) file.id,
  ];
  return {
    'attachments': [for (final file in files) file.id],
    if (refs.isNotEmpty) 'attachment_refs': refs,
  };
}

class QueuedMessage {
  const QueuedMessage(
    this.id,
    this.text, {
    this.attachments = const [],
    this.steer = false,
    this.interrupt = false,
  }) : assert(!steer || !interrupt);
  factory QueuedMessage.fromJson(Map<String, dynamic> j) {
    final refs = (j['attachment_refs'] as List? ?? const []).toSet();
    final files = [for (final file in j['attachments'] as List? ?? const []) ChatAttachment.fromJson(file)];
    return QueuedMessage(
      j['id'],
      j['text'],
      steer: j['steer'],
      interrupt: j['interrupt'] ?? false,
      attachments: [for (final file in files) refs.contains(file.id) ? ChatAttachment.reference(file) : file],
    );
  }
  final String id, text;
  final List<ChatAttachment> attachments;
  final bool steer, interrupt;

  Map<String, dynamic> toJson() => {
    'type': 'queue_add',
    'id': id,
    'text': text,
    'steer': steer,
    if (interrupt) 'interrupt': true,
    ..._attachmentFields(attachments),
  };
}

class QueueChange {
  const QueueChange(this.revision, this.action, {this.id, this.text, this.index});
  final int revision;
  final QueueAction action;
  final String? id, text;
  final int? index;

  Map<String, dynamic> toJson() => {
    'type': 'queue_change',
    'revision': revision,
    'action': switch (action) {
      QueueAction.beginEdit => 'begin_edit',
      QueueAction.cancelEdit => 'cancel_edit',
      _ => action.name,
    },
    'id': ?id,
    'text': ?text,
    'index': ?index,
  };
}

class QueueChanged extends CoreEvent {
  const QueueChanged(this.revision, this.paused, this.pending);
  final int revision;
  final bool paused;
  final List<QueuedMessage> pending;
}

class QueueEditing extends CoreEvent {
  const QueueEditing(this.id);
  final String id;
}

class QueueAck extends CoreEvent {
  const QueueAck(this.id, [this.message]);
  final String id;
  final String? message;
}

class QueueError extends CoreEvent {
  const QueueError(this.message);
  final String message;
}

class QueueApplied extends CoreEvent {
  const QueueApplied(this.id, this.item, this.steer);
  final String id;
  final UserItem item;
  final bool steer;
}

sealed class CoreEvent {
  const CoreEvent();

  static CoreEvent fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'opened' => Opened(
      j['id'] as String?,
      [for (final i in j['items'] as List) TranscriptItem.fromJson(i as Map<String, dynamic>)],
      running: j['running'] as bool,
      goal: Goal.fromJson(j['goal']),
      itemStart: j['item_start'] as int? ?? 0,
      turnStart: j['turn_start'] as int? ?? 0,
      latestRoute: j['latest_route'] == null ? null : TurnModel.fromJson(j['latest_route']),
      pendingRequests: [
        for (final item in j['pending_requests'] as List? ?? const [])
          if (TranscriptItem.fromJson(item) case final RequestItem request) request,
      ],
      activeRuns: [for (final run in j['active_runs'] as List? ?? const []) SubagentRun.fromJson(run)],
      revision: j['revision'],
      requestId: j['request_id'],
      usage: j['usage'] == null ? null : ContextUsage.fromJson(j['usage']),
      resultSeq: j['result_seq'] as int?,
      activity: j['activity'] == null ? null : TurnActivity.fromJson(j['activity']),
    ),
    'goal_changed' => GoalChanged(Goal.fromJson(j['goal'])),
    'queue_changed' => QueueChanged(j['revision'], j['paused'], [
      for (final entry in j['pending'] as List) QueuedMessage.fromJson(entry),
    ]),
    'queue_editing' => QueueEditing(j['id']),
    'queue_ack' => QueueAck(j['id'], j['message']),
    'queue_error' => QueueError(j['message']),
    'queue_applied' => QueueApplied(j['id'], TranscriptItem.fromJson(j['item']) as UserItem, j['steer']),
    'compacted' => Compacted(Checkpoint.fromJson(j['checkpoint'])),
    'command_result' => CommandResult(j['text']),
    'context_changed' => const ContextChanged(),
    'context_usage' => ContextUsage.fromJson(
      j['usage'],
      id: j['id'],
      revision: j['revision'],
      requestId: j['request_id'],
    ),
    'activity' => TurnActivity.fromJson(j['activity']),
    'thought' => ThoughtEvent(j['seconds'] as int),
    'summary_delta' => SummaryDelta(j['id'] as String, j['text'] as String),
    'created' => Created(ConversationSummary.fromJson(j['conversation'] as Map<String, dynamic>)),
    'assistant_start' => const AssistantStart(),
    // A metadata-only delta leaves the text unchanged on older clients.
    'assistant_delta' when j['text'] == '' && j['usage_calls'] != null => AssistantUsage(
      _usageCalls(j),
      usageTotal: _usageTotal(j),
    ),
    'assistant_delta' => AssistantDelta(j['text'] as String),
    'subagent' => SubagentEvent(SubagentRun.fromJson(j['run'] as Map<String, dynamic>)),
    'tool_call' => ToolCallEvent(
      j['id'] as String,
      j['name'] as String,
      j['arguments'],
      startedAt: _unixSeconds(j['started_at']),
    ),
    'tool_result' => ToolResultEvent(j['id'] as String, j['ok'] as bool, j['output'] as String),
    'request' => RequestEvent(j['id'] as String, AgentRequest.fromJson(j['request'] as Map<String, dynamic>)),
    'request_updated' => RequestUpdated(
      j['id'] as String,
      RequestState.fromJson(j['state'] as Map<String, dynamic>),
    ),
    'assistant_attachment' => AssistantAttachmentEvent(
      ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
    ),
    'image' => ImageEvent(j['mime'] as String, j['data'] as String, _imageRatio(j['size'])),
    'turn_done' => TurnDone(resultSeq: j['result_seq'] as int?, stopped: j['stopped'] as bool? ?? false),
    _ => CoreError(j['message'] as String? ?? currentMessages.errorUnknownEvent(j['type'].toString())),
  };
}

class AssistantAttachmentEvent extends CoreEvent {
  const AssistantAttachmentEvent(this.file);
  final ChatAttachment file;
}

class ImageEvent extends CoreEvent {
  const ImageEvent(this.mime, this.data, [this.ratio]);
  final double? ratio;
  final String mime;
  final String data;
}

class ThoughtEvent extends CoreEvent {
  const ThoughtEvent(this.seconds);
  final int seconds;
}

class SummaryDelta extends CoreEvent {
  const SummaryDelta(this.id, this.text);
  final String id;
  final String text;
}

enum TurnPhase { compacting, preparing, reasoning, generating, executing, reviewing, responding }

class TurnActivity extends CoreEvent {
  const TurnActivity(this.phase, this.tool, this.startedAt, this.updatedAt);
  final TurnPhase phase;
  final String? tool;
  final DateTime startedAt;
  final DateTime updatedAt;
  factory TurnActivity.fromJson(Map<String, dynamic> j) => TurnActivity(
    TurnPhase.values.byName(j['phase'] as String),
    j['tool'] as String?,
    DateTime.fromMillisecondsSinceEpoch((j['started_at'] as int) * 1000),
    DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
  );
}

class Opened extends CoreEvent {
  const Opened(
    this.id,
    this.items, {
    required this.running,
    this.itemStart = 0,
    this.turnStart = 0,
    this.latestRoute,
    this.pendingRequests = const [],
    this.activeRuns = const [],
    this.goal,
    this.activity,
    this.resultSeq,
    this.usage,
    this.revision,
    this.requestId,
  });
  final ContextUsage? usage;
  final int? revision, requestId;
  final int? resultSeq;
  final TurnActivity? activity;
  final String? id;
  final List<TranscriptItem> items;
  final int itemStart, turnStart;
  final TurnModel? latestRoute;
  // Sidecars, not transcript entries: never include them in raw cursors.
  final List<RequestItem> pendingRequests;
  final List<SubagentRun> activeRuns;
  final Goal? goal;
  final bool running;
}

class Created extends CoreEvent {
  const Created(this.conversation);
  final ConversationSummary conversation;
}

class AssistantStart extends CoreEvent {
  const AssistantStart();
}

class AssistantUsage extends CoreEvent {
  const AssistantUsage(this.usageCalls, {this.usageTotal});
  final List<ResponseUsageCall> usageCalls;
  final ResponseUsageTotal? usageTotal;
}

class AssistantDelta extends CoreEvent {
  const AssistantDelta(this.text);
  final String text;
}

class SubagentEvent extends CoreEvent {
  const SubagentEvent(this.run, {this.insert = false});
  // Only a batch creates entries. A single update may belong to a run
  // outside the loaded window and must never advance the raw item cursor.
  final bool insert;
  final SubagentRun run;
}

class ToolCallEvent extends CoreEvent {
  const ToolCallEvent(this.id, this.name, this.arguments, {this.startedAt});
  final String id;
  final String name;
  final Object? arguments;
  final DateTime? startedAt;
}

class ToolResultEvent extends CoreEvent {
  const ToolResultEvent(this.id, this.ok, this.output);
  final String id;
  final bool ok;
  final String output;
}

class RequestEvent extends CoreEvent {
  const RequestEvent(this.id, this.request);
  final String id;
  final AgentRequest request;
}

class RequestUpdated extends CoreEvent {
  const RequestUpdated(this.id, this.state);
  final String id;
  final RequestState state;
}

class TurnDone extends CoreEvent {
  const TurnDone({this.stopped = false, this.resultSeq});
  final int? resultSeq;
  final bool stopped;
}

class CoreError extends CoreEvent {
  const CoreError(this.message);
  final String message;
}

/// Session-level notifications are independent of the transcript being streamed.
abstract interface class ChatObserver {
  void conversationsChanged();
  void runningChanged(String? id);
  String? sendError(String id);
}

class ChatConnection {
  factory ChatConnection(CoreConfig config, {void Function()? onReceive}) =>
      config.backend?.chat(config, onReceive) ?? ChatConnection.transport(config, onReceive: onReceive);
  ChatConnection.transport(this.config, {this.onReceive});
  final void Function()? onReceive;
  void ping() => _channel?.sink.add(jsonEncode({'type': 'ping'}));

  /// Message of the [CoreError] emitted when the socket closes.
  static const disconnected = 'disconnected from the server';

  final CoreConfig config;
  ChatObserver? get _observer => config.chatObserver;
  String? _openId;
  bool _opening = false;
  WebSocketChannel? _channel;
  final _events = StreamController<CoreEvent>.broadcast();

  Stream<CoreEvent> get events => _events.stream;

  Future<void> connect() async {
    const options = {
      'compact_runs': 'true',
      'paged_items': 'true',
      'lazy_tools': 'true',
      'bounded_items': 'true',
    };
    final connect = config.connectClient;
    final WebSocketChannel channel;
    if (connect != null) {
      channel = connect.openSocket(Uri(path: '/ws', queryParameters: options).toString());
    } else {
      final uri = config.ws('/ws');
      channel = WebSocketChannel.connect(uri.replace(queryParameters: {...uri.queryParameters, ...options}));
    }
    _channel = channel;
    await channel.ready;
    if (_events.isClosed) return;
    channel.stream.listen(
      (data) {
        if (_events.isClosed) return;
        onReceive?.call();
        final json = jsonDecode(data as String) as Map<String, dynamic>;
        if (json['type'] == 'subagent_batch') {
          // Register every queued sibling in order in the same socket callback.
          for (final run in json['runs'] as List) {
            _events.add(SubagentEvent(SubagentRun.fromJson(run as Map<String, dynamic>), insert: true));
          }
          return;
        }
        if (json['type'] == 'pong') return;
        if (json['type'] == 'conversations_changed') {
          _observer?.conversationsChanged();
          return;
        }
        if (_opening && json['type'] == 'error') {
          // An archive may have occurred while this socket was offline.
          _observer?.conversationsChanged();
        }
        final event = CoreEvent.fromJson(json);
        switch (event) {
          case Opened(:final id, :final running) when id == _openId:
            _opening = false;
            _observer?.runningChanged(running ? id : null);
          case Created(:final conversation) when _openId == null:
            _openId = conversation.id;
            _observer?.runningChanged(_openId);
          case TurnActivity():
            _observer?.runningChanged(_openId);
          case TurnDone() || CommandResult() || CoreError():
            _observer?.runningChanged(null);
          default:
            break;
        }
        _events.add(event);
      },
      onError: (Object e) {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
      onDone: () {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
    );
  }

  /// Switches to a conversation; null starts a new one, in [project] when
  /// given.
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    _openId = id;
    _opening = id != null;
    _channel?.sink.add(
      jsonEncode({
        'type': 'open',
        'queue': true,
        'id': id,
        'project': project,
        'request_id': requestId,
        'selection': ?selection?.toJson(),
      }),
    );
  }

  // The route can still display the old composer until the next frame.
  bool _canSend() {
    final id = _openId;
    if (id == null) return true;
    final error = _opening ? currentMessages.errorConversation : _observer?.sendError(id);
    if (error == null) return true;
    _events.add(CoreError(error));
    return false;
  }

  void execute(ChatCommand command, String instructions, ModelSelection? selection, {Goal? replaceGoal}) {
    if (!_canSend()) return;
    final action = command == ChatCommand.goal ? GoalAction.parse(instructions) : null;
    if (action == null || action == GoalAction.resume) _observer?.runningChanged(_openId);
    _channel?.sink.add(
      jsonEncode({
        'type': 'execute_command',
        'selection': ?selection?.toJson(),
        'command': command.toJson(instructions, replaceGoal: replaceGoal),
      }),
    );
  }

  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) {
    if (!_canSend()) return;
    _observer?.runningChanged(_openId);
    _channel?.sink.add(
      jsonEncode({
        'type': 'user_message',
        'text': text,
        'selection': ?selection?.toJson(),
        if (attachments.isNotEmpty) ..._attachmentFields(attachments),
      }),
    );
  }

  void queueAdd(QueuedMessage message) {
    final id = _openId;
    final error = _opening || id == null ? currentMessages.errorConversation : _observer?.sendError(id);
    if (error != null) {
      _events.add(QueueAck(message.id, error));
      return;
    }
    _channel?.sink.add(jsonEncode(message.toJson()));
  }

  void queueChange(QueueChange change) => _channel?.sink.add(jsonEncode(change.toJson()));

  void stop() => _channel?.sink.add(jsonEncode({'type': 'stop'}));

  /// Asks for the open conversation's context usage with [selection] (or its
  /// own model). The answer arrives as a [ContextUsage] event.
  void usage({required int requestId, ModelSelection? selection}) => _channel?.sink.add(
    jsonEncode({'type': 'usage', 'request_id': requestId, 'selection': ?selection?.toJson()}),
  );

  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) => _respond(request, {
    'type': switch (scope) {
      ApprovalScope.once => 'approve',
      ApprovalScope.capsule => 'approve_capsule',
      ApprovalScope.chat => 'approve_chat',
      ApprovalScope.service => 'approve_service',
      ApprovalScope.tool => 'approve_tool',
    },
  });
  void deny(String request) => _respond(request, {'type': 'deny'});
  void choose(String request, int option) => _respond(request, {'type': 'choose', 'option': option});
  void answer(String request, List<QuestionAnswer> answers) => _respond(request, {
    'type': 'answers',
    'answers': [for (final a in answers) a.toJson()],
  });
  void dismiss(String request) => _respond(request, {'type': 'dismiss'});
  void connected(String request) => _respond(request, {'type': 'connected'});
  void connectionFailed(String request) => _respond(request, {'type': 'connection_failed'});
  void submitForm(String request, Map<String, Object?> values) =>
      _respond(request, {'type': 'form', 'values': values});
  void linkDone(String request) => _respond(request, {'type': 'done'});

  void verify(String request, List<int> sealedCode) =>
      _respond(request, {'type': 'verification', 'sealed_code': sealedCode});

  /// Sends credential values. They go to the vault on the server and are
  /// never sent back; the caller should clear its fields after this.
  void submitCredential(String request, Map<String, String> fields) =>
      _respond(request, {'type': 'credential', 'fields': fields});

  void _respond(String request, Map<String, Object?> response) =>
      _channel?.sink.add(jsonEncode({'type': 'respond', 'request': request, 'response': response}));

  Future<void> close() async {
    await _events.close();
    await _channel?.sink.close();
  }
}

typedef ResourceVersions = ({
  String instanceId,
  int projects,
  int conversations,
  Map<String, int> collections,
});

extension ResourceVersionWire on ResourceVersions {
  static String? fileConversation(Map<String, dynamic> json) => json['file_conversation'] as String?;

  static ResourceVersions decode(Map<String, dynamic> json) => (
    instanceId: json['instance_id'] as String,
    projects: json['projects'] as int,
    conversations: json['conversations'] as int,
    collections: (json['collections'] as Map?)?.cast<String, int>() ?? const {},
  );

  ResourceVersions merge(ResourceVersions other) => (
    instanceId: instanceId,
    projects: projects > other.projects ? projects : other.projects,
    conversations: conversations > other.conversations ? conversations : other.conversations,
    collections: {
      ...collections,
      for (final entry in other.collections.entries)
        if ((collections[entry.key] ?? -1) < entry.value) entry.key: entry.value,
    },
  );
}

/// Committed sidebar metadata. Only changes carry a notification intent.
class ConversationActivity {
  const ConversationActivity({
    required this.id,
    this.project,
    this.state = 'idle',
    this.outcome,
    this.resultSeq = 0,
    this.readSeq = 0,
    this.phase,
    this.startedAtMs,
    this.turnId,
    this.revision = 0,
  });
  final String id, state;
  final String? project, outcome, turnId;
  final TurnPhase? phase;
  ConversationActivity withPhase(TurnPhase value) => ConversationActivity(
    id: id,
    project: project,
    state: state,
    outcome: outcome,
    resultSeq: resultSeq,
    readSeq: readSeq,
    startedAtMs: startedAtMs,
    turnId: turnId,
    revision: revision,
    phase: value,
  );
  final int? startedAtMs;
  final int resultSeq, readSeq, revision;
  bool get unread => resultSeq > readSeq;
  ConversationActivity.fromJson(Map<String, dynamic> j)
    : phase = null,
      id = j['id'],
      project = j['project'],
      state = j['state'],
      outcome = j['outcome'],
      turnId = j['turn_id'],
      startedAtMs = j['started_at_ms'],
      resultSeq = j['result_seq'],
      readSeq = j['read_seq'],
      revision = j['revision'];
}
