part of '../core_client.dart';

final _connectIdPattern = RegExp(r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$');

String _connectId(String id) {
  if (!_connectIdPattern.hasMatch(id)) throw const FormatException('Invalid Connect ID');
  return id;
}

extension ConnectAdmin on CoreApi {
  Future<({bool remote, bool mobile})> connectCapabilities() async {
    const unavailable = (remote: false, mobile: false);
    if (config.connectClient != null) return unavailable;
    try {
      final body = await _connectRequest('GET', 'capabilities');
      if (body case {'remote_access_enabled': bool remote, 'mobile_notifications_enabled': bool mobile}) {
        return (remote: remote, mobile: mobile);
      }
      return unavailable;
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 405 || e.status == 501) return unavailable;
      rethrow;
    }
  }

  Future<ConnectServiceSettings> connectSettings() => _connectRead('settings', _parseSettings);

  ConnectServiceSettings _parseSettings(Object? body) {
    try {
      return ConnectServiceSettings.fromJson(body as Map<String, dynamic>);
    } catch (_) {
      throw ApiException(0, currentMessages.errorResponse);
    }
  }

  Future<ConnectServiceSettings> changeConnectSettings(
    ConnectServiceSettings reviewed, {
    required bool remote,
    required bool mobile,
  }) async {
    final result = _parseSettings(
      await _connectRequest(
        'PUT',
        'settings',
        change: reviewed.change(remote: remote, mobile: mobile),
      ),
    );
    if (result.remote != remote ||
        result.mobile != mobile ||
        result.revision <= reviewed.revision ||
        result.origin != reviewed.origin ||
        !result.editable) {
      throw ApiException(0, currentMessages.errorResponse);
    }
    return result;
  }

  Future<ConnectServiceSettings> changeConnectOrigin(ConnectServiceSettings reviewed, String origin) async {
    final result = _parseSettings(
      await _connectRequest('PUT', 'origin', change: reviewed.changeOrigin(origin)),
    );
    if (result.remote ||
        result.mobile ||
        result.state != ConnectServiceState.disabled ||
        result.revision <= reviewed.revision ||
        result.origin != origin ||
        !result.canChangeOrigin) {
      throw ApiException(0, currentMessages.errorResponse);
    }
    return result;
  }

  Future<IssuedConnectInvite> issueConnectInvite({
    required bool push,
    required bool remote,
    bool includeServerName = false,
  }) async {
    if (!push && !remote) throw ArgumentError('Select a Connect permission');
    final result = await _connectRequest(
      'POST',
      'invites',
      issue: IssueConnectInvite(push: push, remote: remote, includeServerName: includeServerName),
    );
    try {
      final issued = IssuedConnectInvite.fromJson(result as Map<String, dynamic>);
      final invite = ConnectInvite.parse(issued.link);
      if (issued.id == invite.inviteId &&
          issued.expiresAt == invite.expiresAt &&
          invite.push == push &&
          invite.remote == remote) {
        return issued;
      }
    } on TypeError {
      // Never include the invitation in diagnostics.
    } on FormatException {
      // Reject malformed or expired links before displaying them.
    }
    throw ApiException(0, currentMessages.errorResponse);
  }

  Future<List<ConnectDeviceView>> connectDevices() => _connectRead(
    'devices',
    (body) => (body as List).cast<Map<String, dynamic>>().map(ConnectDeviceView.fromJson).toList(),
  );

  Future<void> renameConnectDevice(String id, String name) async {
    final label = name.trim();
    if (label.isEmpty ||
        label.runes.length > 80 ||
        RegExp(r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]').hasMatch(name)) {
      throw const FormatException('Invalid device name');
    }
    await _connectRequest('PATCH', 'devices/${_connectId(id)}', change: {'name': label});
  }

  Future<void> disableConnectPermission(String id, {required bool push}) async {
    await _connectRequest('PATCH', 'devices/${_connectId(id)}', change: {(push ? 'push' : 'remote'): false});
  }

  Future<void> revokeConnectDevice(String id) async {
    await _connectRequest('DELETE', 'devices/${_connectId(id)}');
  }

  Future<ConnectInviteStatus> connectInviteStatus(String id) async => _connectRead(
    'invites/${_connectId(id)}',
    (body) => ConnectInviteStatus.fromJson(body as Map<String, dynamic>),
  );

  /// Send exactly the fingerprint reviewed by the user, never a refreshed claim.
  Future<void> approveConnectInvite(String id, {required String fingerprint}) async {
    await _connectRequest(
      'POST',
      'invites/${_connectId(id)}/approve',
      approval: ApproveConnectInvite(fingerprint: fingerprint),
    );
  }

  Future<void> cancelConnectInvite(String id) async {
    await _connectRequest('DELETE', 'invites/${_connectId(id)}');
  }

  Future<T> _connectRead<T>(String path, T Function(Object?) parse) async {
    final body = await _connectRequest('GET', path);
    try {
      return parse(body);
    } on TypeError {
      throw ApiException(0, currentMessages.errorResponse);
    }
  }

  Future<Object?> _connectRequest(
    String method,
    String path, {
    ApproveConnectInvite? approval,
    IssueConnectInvite? issue,
    Map<String, dynamic>? change,
  }) {
    if (config.connectClient != null) throw StateError('Direct session required');
    // Strip untrusted diagnostics before CoreApi dispatches failure callbacks.
    Future<http.Response> send() async {
      final http.Response response;
      try {
        final request = http.Request(method, config.http('/api/connect/$path'))
          ..followRedirects = false
          ..headers.addAll(_headers);
        if (change != null) request.body = jsonEncode(change);
        if (issue != null) request.body = jsonEncode(issue.toJson());
        if (approval != null) request.body = jsonEncode(approval.toJson());
        response = await http.Response.fromStream(await _http.send(request));
      } catch (_) {
        throw http.ClientException('Connect request failed');
      }
      final status = response.statusCode;
      if (status ==
          (issue != null
              ? 201
              : method == 'GET' || method == 'PUT'
              ? 200
              : 204)) {
        return response;
      }
      return http.Response('', status >= 400 ? status : 502);
    }

    return _json(
      send(),
      readOnly: method == 'GET',
      limit: change == null ? null : const Duration(seconds: 15),
    );
  }
}
