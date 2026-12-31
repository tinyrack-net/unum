/// Content-free activity metadata. issuedAt and expiresAt are Unix seconds.
final class ConnectPushEvent {
  final int v;
  final String eventId;
  final String serverId;
  final String accountId;
  final String sessionId;
  final String conversationId;
  final int revision;
  final String event;
  final int? elapsedMs;
  final int issuedAt;
  final int expiresAt;

  ConnectPushEvent.fromJson(Map<String, dynamic> json)
    : v = _number(json['v']),
      eventId = _id(json['event_id']),
      serverId = _id(json['server_id']),
      accountId = _id(json['account_id']),
      sessionId = _id(json['session_id']),
      conversationId = _id(json['conversation_id']),
      revision = _number(json['revision']),
      event = switch (json['event']) {
        'completed' => 'completed',
        'failed' => 'failed',
        'waiting' => 'waiting',
        _ => _invalid(),
      },
      elapsedMs = json['elapsed_ms'] == null ? null : _number(json['elapsed_ms']),
      issuedAt = _number(json['issued_at']),
      expiresAt = _number(json['expires_at']) {
    if (v != 1 ||
        eventId[14] != '4' ||
        !'89ab'.contains(eventId[19]) ||
        expiresAt <= issuedAt ||
        json.length != (json.containsKey('elapsed_ms') ? 11 : 10)) {
      _invalid();
    }
  }

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static String _id(Object? value) => value is String && _uuid.hasMatch(value) ? value : _invalid();
  static int _number(Object? value) => value is int && value >= 0 ? value : _invalid();
  static Never _invalid() => throw const FormatException('Invalid Connect push event');

  Map<String, dynamic> toJson() => {
    'v': v,
    'event_id': eventId,
    'server_id': serverId,
    'account_id': accountId,
    'session_id': sessionId,
    'conversation_id': conversationId,
    'revision': revision,
    'event': event,
    if (elapsedMs != null) 'elapsed_ms': elapsedMs,
    'issued_at': issuedAt,
    'expires_at': expiresAt,
  };
}
