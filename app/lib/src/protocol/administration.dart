part of '../core_client.dart';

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
