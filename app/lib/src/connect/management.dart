import 'invite.dart' show parseConnectOrigin;

/// One entry in GET /api/connect/devices. The ID is the session ID.
final class ConnectDeviceView {
  final String id;
  final String name;
  final String fingerprint;
  final bool push;
  final bool remote;
  final bool current;
  final int? createdAt, lastSeen;
  final String? platform;

  ConnectDeviceView.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      fingerprint = json['fingerprint'] as String,
      push = json['push'] as bool,
      remote = json['remote'] as bool,
      current = json['current'] as bool,
      createdAt = json['created_at'] as int?,
      lastSeen = json['last_seen'] as int?,
      platform = json['platform'] as String?;
}

/// The claiming device's name and fingerprint are null before claim.
final class ConnectInviteStatus {
  final String id;
  final int expiresAt;
  final bool push;
  final bool remote;
  final String? name;
  final String? fingerprint;
  final bool approved;

  ConnectInviteStatus.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      expiresAt = json['expires_at'] as int,
      push = json['push'] as bool,
      remote = json['remote'] as bool,
      name = json['name'] as String?,
      fingerprint = json['fingerprint'] as String?,
      approved = json['approved'] as bool;
}

final class ApproveConnectInvite {
  final String fingerprint;

  const ApproveConnectInvite({required this.fingerprint});

  Map<String, dynamic> toJson() => {'fingerprint': fingerprint};
}

final class IssueConnectInvite {
  final bool push;
  final bool remote;

  final bool includeServerName;
  const IssueConnectInvite({required this.push, required this.remote, this.includeServerName = false});

  Map<String, dynamic> toJson() => {
    'push': push,
    'remote': remote,
    if (includeServerName) 'include_server_name': true,
  };
}

/// POST only. Never log or persist the one-time link.
final class IssuedConnectInvite {
  final String id;
  final int expiresAt;
  final String link;

  IssuedConnectInvite.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      expiresAt = json['expires_at'] as int,
      link = json['link'] as String;

  @override
  String toString() => 'IssuedConnectInvite(<redacted>)';
}

enum ConnectServiceState { unavailable, disabled, starting, active, failed, managed }

/// A server snapshot, not a client preference. Keep the exact reviewed origin.
final class ConnectServiceSettings {
  final ConnectServiceState state;
  static const officialOrigin = 'https://connect.unum.tinyrack.net';
  final String? origin, defaultOrigin;
  final int revision;
  final bool enabled;
  final bool remote, mobile, pushSupported;
  final bool legacy;

  ConnectServiceSettings.fromJson(Map<String, dynamic> json)
    : state = ConnectServiceState.values.byName(json['state'] as String),
      origin = json['origin'] as String?,
      defaultOrigin = json['default_origin'] as String?,
      revision = json['revision'] as int,
      legacy =
          !json.containsKey('remote_access_enabled') && !json.containsKey('mobile_notifications_enabled'),
      remote = (json['remote_access_enabled'] ?? false) as bool,
      mobile = (json['mobile_notifications_enabled'] ?? false) as bool,
      pushSupported = (json['push_supported'] ?? false) as bool,
      enabled = json['enabled'] as bool {
    final value = origin;
    if ((!legacy &&
            (json['remote_access_enabled'] is! bool ||
                json['mobile_notifications_enabled'] is! bool ||
                enabled != (remote || mobile))) ||
        !json.containsKey('origin') ||
        revision < 0 ||
        (state == ConnectServiceState.disabled && enabled) ||
        ((state == ConnectServiceState.active || state == ConnectServiceState.starting) && !enabled)) {
      throw const FormatException('Invalid Connect settings');
    }
    if (value != null) parseConnectOrigin(value);
    if (defaultOrigin != null) parseConnectOrigin(defaultOrigin);
  }

  bool get canChangeOrigin => editable && defaultOrigin != null;
  bool get official => origin != null && parseConnectOrigin(origin).origin == officialOrigin;

  Map<String, dynamic> changeOrigin(String next) {
    if (!canChangeOrigin ||
        next != parseConnectOrigin(next).origin ||
        next == parseConnectOrigin(origin).origin) {
      throw StateError('Select a different Connect origin');
    }
    return {'revision': revision, 'origin': next, 'policy': 1};
  }

  bool get editable =>
      !legacy &&
      origin != null &&
      state != ConnectServiceState.managed &&
      state != ConnectServiceState.unavailable;

  /// One confirmation covers exactly one service. Never infer consent for the other.
  Map<String, dynamic> change({required bool remote, required bool mobile}) {
    final remoteChanged = this.remote != remote;
    final mobileChanged = this.mobile != mobile;
    if (!editable || remoteChanged == mobileChanged) {
      throw StateError('Select one editable Connect service');
    }
    if (mobile && !pushSupported) throw StateError('Notifications unavailable');
    return {
      'enabled': remote || mobile,
      'remote_access_enabled': remote,
      'mobile_notifications_enabled': mobile,
      'revision': revision,
      'origin': origin,
      'policy': 1,
    };
  }
}
