import 'dart:async';

import 'package:flutter/services.dart';

import 'pair_socket_io.dart';
import 'session_socket_io.dart';

/// Non-secret registration metadata. Native code authenticates every lookup;
/// discovering a reference is NOT login or proof of a current server session.
final class SessionReference {
  const SessionReference(this.pair, this.directOrigin, this.remote);
  final StoredPair pair;
  final String? directOrigin;
  final bool remote;
  static const _channel = MethodChannel('net.tinyrack.unum/connect_tls');
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
  static final _pin = RegExp(r'^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$');
  Map<String, Object> get _identity => {
    'serverId': pair.serverId,
    'serverCertSha256': pair.serverCertSha256,
    'accountId': pair.accountId,
    'sessionId': pair.sessionId,
  };
  Map<String, Object?> get fields => {
    ..._identity,
    'deviceFingerprint': pair.deviceFingerprint,
    'directOrigin': directOrigin,
    'remote': remote,
  };
  static Future<SessionReference?> restore() async {
    final m = await _channel
        .invokeMapMethod<String, dynamic>('restoreSession', const {})
        .timeout(const Duration(seconds: 5));
    if (m == null) return null;
    const keys = {
      'serverId',
      'serverCertSha256',
      'accountId',
      'sessionId',
      'deviceFingerprint',
      'directOrigin',
      'remote',
    };
    if (m.length != keys.length ||
        !keys.containsAll(m.keys) ||
        m['remote'] is! bool ||
        !['serverId', 'accountId', 'sessionId'].every((k) => m[k] is String && _uuid.hasMatch(m[k])) ||
        !['serverCertSha256', 'deviceFingerprint'].every((k) => m[k] is String && _pin.hasMatch(m[k])) ||
        (m['directOrigin'] != null && m['directOrigin'] is! String)) {
      throw const FormatException('Invalid registration');
    }
    final StoredPair pair = (
      serverId: m['serverId'],
      serverCertSha256: m['serverCertSha256'],
      accountId: m['accountId'],
      sessionId: m['sessionId'],
      deviceFingerprint: m['deviceFingerprint'],
    );
    final direct = m['directOrigin'] as String?;
    if (direct == null && m['remote'] != true) throw const FormatException('No permitted path');
    if (direct != null) SessionSocketFactory((directOrigin: direct, pair: pair));
    return SessionReference(pair, direct, m['remote']);
  }

  Future<bool> remember() async =>
      await _channel.invokeMethod<bool>('rememberSession', fields).timeout(const Duration(seconds: 5)) ==
      true;
  Future<void> clear() =>
      _channel.invokeMethod<void>('clearSession', _identity).timeout(const Duration(seconds: 5));
}
