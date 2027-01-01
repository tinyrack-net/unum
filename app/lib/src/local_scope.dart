import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'core_client.dart';

/// Namespace local state by authenticated account, never by email or server
/// alone. Supply only an ID verified for this login. Until available, isolate
/// even successive logins, without putting the bearer token in preference keys.
String localScope(CoreConfig config, {String? accountId}) {
  final token = config.token;
  if (token == null || token.isEmpty) throw StateError('Sign-in required');
  final identity = accountId != null && accountId.trim().isNotEmpty
      ? ['account', accountId]
      : ['session', token];
  // Preserve the direct-login namespace; never inherit former host grants.
  final scope = ['unum-local-v1', CoreConfig.normalize(config.baseUrl), false, identity];
  return sha256.convert(utf8.encode(jsonEncode(scope))).toString();
}
