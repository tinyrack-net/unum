import 'dart:convert';

import 'invite.dart';

/// Only for a pinned, mutually authenticated stream. Includes the LF.
const connectPairFrameBytes = 4096;

/// Contains the invite secret. Never log or retry on another connection.
String connectClaimFrame(ConnectInvite invite, String name) {
  if (invite.expiresAt <= DateTime.now().millisecondsSinceEpoch ~/ 1000 ||
      name.trim().isEmpty ||
      name.runes.length > 80 ||
      name.contains(RegExp(r'[\x00-\x1f\x7f-\x9f]'))) {
    _invalid();
  }
  final json = jsonEncode({
    'type': 'claim',
    'server_id': invite.serverId,
    'invite_id': invite.inviteId,
    'secret': invite.secret,
    'name': name,
  });
  if (utf8.encode(json).length >= connectPairFrameBytes) _invalid();
  return '$json\n';
}

String connectPollFrame() => '{"type":"poll"}\n';

enum ConnectPairState { claimed, pending, paired, error }

final class ConnectPairResponse {
  final ConnectPairState state;
  final String? sessionId;
  final String? accountId;

  /// Only native storage confirmation can produce a paired response.
  bool get stored => state == ConnectPairState.paired;

  const ConnectPairResponse._(this.state, [this.sessionId, this.accountId]);

  /// Accept one line with or without its LF. Bound incoming bytes before decoding.
  factory ConnectPairResponse.parse(String line) {
    if (line.length > connectPairFrameBytes) _invalid();
    if (line.endsWith('\n')) line = line.substring(0, line.length - 1);
    if (line.contains('\n') || utf8.encode(line).length >= connectPairFrameBytes) _invalid();
    try {
      final seen = <String>{};
      final data = jsonDecode(
        line,
        reviver: (key, value) {
          if (key == 'token') _invalid();
          if (key != null && (key is! String || !seen.add(key))) _invalid();
          return value;
        },
      );
      if (data is! Map<String, dynamic>) _invalid();
      if (data.length == 1) {
        return switch (data['type']) {
          'claimed' => const ConnectPairResponse._(ConnectPairState.claimed),
          'pending' => const ConnectPairResponse._(ConnectPairState.pending),
          'error' => const ConnectPairResponse._(ConnectPairState.error),
          _ => _invalid(),
        };
      }
      final id = data['session_id'];
      final accountId = data['account_id'];
      if (data.length != 4 ||
          data['type'] != 'paired' ||
          id is! String ||
          !_uuidV4.hasMatch(id) ||
          accountId is! String ||
          !_uuidV4.hasMatch(accountId) ||
          data['stored'] != true) {
        _invalid();
      }
      return ConnectPairResponse._(ConnectPairState.paired, id, accountId);
    } on FormatException {
      _invalid();
    }
  }

  @override
  String toString() => 'ConnectPairResponse($state, <redacted>)';
}

final _uuidV4 = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
Never _invalid() => throw const FormatException('Invalid pairing frame');
