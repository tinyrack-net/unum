part of '../core_client.dart';

/// Validate compatibility before reading any version-specific fields.
class ServerStatus {
  factory ServerStatus.fromJson(Map<String, dynamic> json) {
    final version = json['protocol_version'];
    if (version is! int || version != appProtocolVersion) {
      throw ApiException(0, currentMessages.coreProtocolMismatch, code: 'protocol_mismatch');
    }
    return ServerStatus._(_ServerStatusWire.fromJson(json));
  }

  ServerStatus._(this._wire) : configured = _wire.configured;
  ServerStatus.afterSetup(ServerStatus original) : _wire = original._wire, configured = true;

  final _ServerStatusWire _wire;
  final bool configured;
  int get protocolVersion => _wire.protocolVersion;
  String get name => _wire.name;
  String get version => _wire.version;
  String? get setupConnectOrigin => configured ? null : _wire.setupConnectOrigin;
  bool get setupMobileSupported => !configured && _wire.setupMobileSupported == true;
  String get authMode => _wire.auth.mode;
  String? get oidcName => _wire.auth.displayName;
  bool get oidcOnly => authMode == 'oidc';
  bool get oidcSetup => !configured && authMode != 'password';
  LlmDefaults get llmDefaults => _wire.llmDefaults;
}
