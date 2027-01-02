part of '../core_client.dart';

enum BrokerUnavailable { disabledByAdmin, unsupported }

/// The server supplies the authenticated binding. The client never chooses it.
final class BrokerStatus {
  const BrokerStatus({
    required this.available,
    required this.serverId,
    required this.accountId,
    required this.sessionId,
    this.deviceId,
    this.expiresAt,
    this.pending = false,
  });
  final bool available, pending;
  final String serverId, accountId, sessionId;
  final String? deviceId;
  final int? expiresAt;
}

final class BrokerReceipt {
  const BrokerReceipt({required this.deviceId, required this.expiresAt, required this.wrappedKey});
  final String deviceId;
  final int expiresAt;
  final Uint8List wrappedKey;
  @override
  String toString() => 'BrokerReceipt(<redacted>)';
}

String _brokerId(Object? value, {bool account = false}) {
  if (value is! String ||
      !_connectIdPattern.hasMatch(value) ||
      value.toLowerCase() != value ||
      (!account && (value[14] != '4' || !'89ab'.contains(value[19])))) {
    throw const FormatException('Invalid registration');
  }
  return value;
}

extension NotificationBroker on CoreApi {
  Future<BrokerStatus?> notificationsStatus({void Function(BrokerUnavailable)? onUnavailable}) async {
    try {
      final data = (await _notifications('GET'))!;
      if (data.containsKey('reason')) {
        if (data['available'] != false || data.length != 2) throw const FormatException();
        final reason = switch (data['reason']) {
          'disabled_by_admin' => BrokerUnavailable.disabledByAdmin,
          'unsupported' => BrokerUnavailable.unsupported,
          _ => throw const FormatException(),
        };
        onUnavailable?.call(reason);
        return null;
      }
      final device = data['device_id'];
      final expiry = data['expires_at'];
      if ((device == null) != (expiry == null) || (expiry != null && (expiry is! int || expiry <= 0))) {
        throw const FormatException();
      }
      return BrokerStatus(
        available: data['available'] as bool,
        serverId: _brokerId(data['server_id']),
        accountId: _brokerId(data['account_id'], account: true),
        sessionId: _brokerId(data['session_id']),
        deviceId: device == null ? null : _brokerId(device),
        expiresAt: expiry as int?,
        pending: (data['pending'] ?? false) as bool,
      );
    } catch (_) {
      return null;
    }
  }

  Future<BrokerReceipt> registerNotifications({
    required String provider,
    required Uint8List token,
    required Uint8List publicKey,
    required String? previous,
  }) async {
    try {
      if (publicKey.length < 250 || publicKey.length > 300 || token.isEmpty || token.length > 4096) {
        throw const FormatException();
      }
      final value = ascii.decode(token);
      if (!(provider == 'fcm' && RegExp(r'^[A-Za-z0-9_:-]+$').hasMatch(value) ||
          provider == 'apns' && RegExp(r'^(?:[a-fA-F0-9]{2}){1,256}$').hasMatch(value))) {
        throw const FormatException();
      }
      final result = await _notifications(
        'PUT',
        body: {
          'provider': provider,
          'token': value,
          'public_key': base64Url.encode(publicKey).replaceAll('=', ''),
          'previous': previous == null ? null : _brokerId(previous),
          'consent': 'push-v2',
        },
      );
      final encoded = result!['wrapped_key'] as String;
      if (encoded.length != 342) throw const FormatException();
      final wrapped = base64Url.decode(base64Url.normalize(encoded));
      if (wrapped.length != 256 || base64Url.encode(wrapped) != '$encoded==') throw const FormatException();
      final until = result['expires_at'] as int;
      if (until <= DateTime.now().millisecondsSinceEpoch ~/ 1000) throw const FormatException();
      return BrokerReceipt(deviceId: _brokerId(result['device_id']), expiresAt: until, wrappedKey: wrapped);
    } catch (_) {
      throw StateError('Notification registration failed');
    }
  }

  Future<void> disableNotifications() async {
    await _notifications('DELETE');
  }

  // No general proxy, cookies, redirects, retries or raw provider diagnostics.
  Future<Map<String, dynamic>?> _notifications(String method, {Map<String, Object?>? body}) async {
    final url = config.http('/api/connect/notifications');
    if (config.connectClient == null &&
        (url.scheme != 'https' ||
            url.host.isEmpty ||
            url.userInfo.isNotEmpty ||
            url.hasQuery ||
            url.hasFragment ||
            config.backend != null ||
            config.token?.isNotEmpty != true)) {
      throw StateError('Authenticated HTTPS required');
    }
    final req = http.Request(method, url)
      ..followRedirects = false
      ..maxRedirects = 0;
    if (config.connectClient == null) req.headers['authorization'] = 'Bearer ${config.token}';
    if (body != null) {
      req.headers['content-type'] = 'application/json';
      req.bodyBytes = utf8.encode(jsonEncode(body));
    }
    try {
      final response = await _http.send(req).timeout(const Duration(seconds: 35));
      final bytes = BytesBuilder();
      await for (final chunk in response.stream.timeout(const Duration(seconds: 8))) {
        if (bytes.length + chunk.length > 2048) throw const FormatException();
        bytes.add(chunk);
      }
      if (response.statusCode !=
          (method == 'PUT'
              ? 201
              : method == 'DELETE'
              ? 204
              : 200)) {
        throw const FormatException();
      }
      if (method == 'DELETE') return null;
      return jsonDecode(utf8.decode(bytes.takeBytes())) as Map<String, dynamic>;
    } catch (_) {
      throw StateError('Notification service unavailable');
    }
  }
}
