import 'dart:convert';

final class ConnectInviteExpired extends FormatException {
  const ConnectInviteExpired() : super('Expired connect invitation');
}

const _trustedRelay = String.fromEnvironment(
  'UNUM_CONNECT_ORIGIN',
  defaultValue: 'https://connect.unum.tinyrack.net',
);

/// An untrusted QR invitation, not proof of server identity or authorization.
/// Never log the scanned link, [secret], or the result of [toLink].
final class ConnectInvite {
  static const _prefix = 'unum://connect/v1#';
  static const _fields = {
    'v',
    'server_id',
    'server_name',
    'invite_id',
    'secret',
    'fingerprint',
    'expires_at',
    'direct_url',
    'relay_url',
    'remote',
    'push',
  };

  final String serverId;
  final String? serverName;
  final String inviteId;
  final String secret;
  final String fingerprint;
  final int expiresAt;
  final Uri? directUrl;
  final Uri? relayUrl;
  final bool remote;
  final bool push;

  const ConnectInvite._(
    this.serverId,
    this.serverName,
    this.inviteId,
    this.secret,
    this.fingerprint,
    this.expiresAt,
    this.directUrl,
    this.relayUrl,
    this.remote,
    this.push,
  );

  factory ConnectInvite.parse(String link, {DateTime? now}) {
    if (!link.startsWith(_prefix) || link.length > 4096) _invalid();
    try {
      final bytes = _decode(link.substring(_prefix.length));
      final seen = <String>{};
      final data = jsonDecode(
        utf8.decode(bytes),
        reviver: (key, value) {
          // v1 is flat. Reject duplicate names before the decoder overwrites them.
          if (key != null && (key is! String || !seen.add(key) || value is Map || value is List)) {
            _invalid();
          }
          return value;
        },
      );
      if (data is! Map<String, dynamic>) _invalid();
      return ConnectInvite.fromJson(data, now: now);
    } on ConnectInviteExpired {
      rethrow;
    } on FormatException {
      // Decoder exceptions may carry the entire scanned input as source.
      _invalid();
    }
  }

  factory ConnectInvite.fromJson(Map<String, Object?> data, {DateTime? now}) {
    final version = data['v'];
    final expires = data['expires_at'];
    final remote = data['remote'];
    final push = data['push'];
    if (!data.keys.every(_fields.contains) ||
        version is! int ||
        version != 1 ||
        expires is! int ||
        expires > 8640000000000 ||
        remote is! bool ||
        push is! bool) {
      _invalid();
    }
    final direct = data.containsKey('direct_url') ? _origin(data['direct_url']) : null;
    final relay = data.containsKey('relay_url') ? _origin(data['relay_url']) : null;
    if (remote ? relay == null : (direct == null || !push)) _invalid();
    final name = data['server_name'];
    if (data.containsKey('server_name') &&
        (name is! String ||
            name.isEmpty ||
            name.trim() != name ||
            name.runes.length > 64 ||
            RegExp(r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]').hasMatch(name))) {
      _invalid();
    }
    final invite = ConnectInvite._(
      _id(data['server_id']),
      name as String?,
      _id(data['invite_id']),
      _token(data['secret']),
      _token(data['fingerprint']),
      expires,
      direct,
      relay,
      remote,
      push,
    );
    if (expires <= _seconds(now)) throw const ConnectInviteExpired();
    return invite;
  }

  // A name is display metadata only. Never route an untrusted host automatically.
  bool get canAutoRequest {
    final left = expiresAt - _seconds(null);
    return remote &&
        !push &&
        directUrl == null &&
        serverName != null &&
        relayUrl?.origin == _trustedRelay &&
        left > 0 &&
        left <= 120 &&
        fingerprint != secret;
  }

  /// Check the TLS-bound claim before enabling approval. Never display this value.
  static bool validDeviceFingerprint(String value) {
    try {
      return _token(value) == value;
    } on FormatException {
      return false;
    }
  }

  String toLink({DateTime? now}) {
    if (expiresAt <= _seconds(now)) _invalid();
    final json = jsonEncode({
      'v': 1,
      'server_id': serverId,
      if (serverName != null) 'server_name': serverName,
      'invite_id': inviteId,
      'secret': secret,
      'fingerprint': fingerprint,
      'expires_at': expiresAt,
      if (directUrl != null) 'direct_url': directUrl!.origin,
      if (relayUrl != null) 'relay_url': relayUrl!.origin,
      'remote': remote,
      'push': push,
    });
    return '$_prefix${_encode(utf8.encode(json))}';
  }

  @override
  String toString() => 'ConnectInvite(<redacted>)';
}

Never _invalid() => throw const FormatException('Invalid or expired connect invitation');
int _seconds(DateTime? now) => (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

List<int> _decode(String text) {
  if (text.isEmpty || text.contains(RegExp('[^A-Za-z0-9_-]'))) _invalid();
  final bytes = base64Url.decode(base64Url.normalize(text));
  if (_encode(bytes) != text) _invalid();
  return bytes;
}

String _token(Object? value) {
  if (value is! String || value.length != 43 || _decode(value).length != 32) _invalid();
  return value;
}

final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
String _id(Object? value) {
  if (value is! String || !_uuid.hasMatch(value)) _invalid();
  return value;
}

// Check raw authority before Uri can normalize dot segments, escapes or empty userinfo.
final _https = RegExp(r'^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?/?$', caseSensitive: false);
final _label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$', caseSensitive: false);

/// Apply the same strict HTTPS authority checks to provider settings and invitations.
Uri parseConnectOrigin(Object? value) => _origin(value);

Uri _origin(Object? value) {
  if (value is! String || value.length > 270) _invalid();
  final match = _https.firstMatch(value);
  if (match == null) _invalid();
  final host = match[1]!;
  if (!host.startsWith('[')) {
    final labels = host.split('.');
    if (host.length > 253 || !labels.every(_label.hasMatch)) _invalid();
    // Disallow ambiguous abbreviated, hex and octal IPv4 spellings.
    if (RegExp(r'^(?:[0-9]+|0x[0-9a-f]*)$', caseSensitive: false).hasMatch(labels.last)) {
      if (labels.length != 4 ||
          !labels.every((s) {
            final n = int.tryParse(s);
            return n != null && n >= 0 && n <= 255 && '$n' == s;
          })) {
        _invalid();
      }
    }
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.port < 1 || uri.port > 65535) _invalid();
  return Uri.parse(uri.origin);
}
