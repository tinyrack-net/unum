part of '../core_client.dart';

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
