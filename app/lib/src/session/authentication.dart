part of '../session.dart';

/// Login attempts, callback ownership and serialized direct-login persistence.
/// The session binds a verified identity to device services and live resources.
mixin _Authentication on ChangeNotifier {
  SettingsStore get _store;
  CoreConfig? get config;
  CoreApi get api;
  void _set(AppStage stage);
  Future<void> signedIn(String token);

  late final Map<String, String>? _callback;
  String? _accountId;
  String? get accountId => _accountId;
  bool get isConnect => config?.connectClient != null;
  bool get hasSession => config?.token != null || isConnect;
  AppStage stage = AppStage.loading;
  ServerStatus? status;
  String? error;
  String? setupTicket;
  String? confirmation;
  bool signedOut = false;
  int _attempt = 0;
  bool _handledCallback = false;
  Duration get _initLimit => const Duration(seconds: 10);

  Future<void> _identify(CoreConfig login) async {
    final me = await api.me().timeout(_initLimit);
    if (!identical(config, login)) return;
    if (me.status != AccountStatus.active || me.id.trim().isEmpty) {
      throw ApiException(403, currentMessages.authInvalidResponse);
    }
    _accountId = me.id;
  }

  void _requireDirect(CoreConfig c) {
    final host = Uri.tryParse(CoreConfig.normalize(c.baseUrl))?.host;
    if (c.connectClient != null || host?.replaceFirst(RegExp(r'\.$'), '') == CoreConfig.connectOrigin.host) {
      throw ArgumentError('Connect requires a protected session');
    }
  }

  Future<void> signInOidc({Map<String, String>? proof}) async {
    if (isConnect) return;
    final attempt = ++_attempt;
    final client = api;
    final retry = error != null;
    signedOut = false;
    confirmation = null;
    error = null;
    _set(AppStage.loading);
    try {
      if (proof == null) {
        final random = Random.secure();
        final verifier = base64Url.encode(List.generate(32, (_) => random.nextInt(256)));
        final start = await client
            .oidc('start', {
              'challenge': sha256.convert(utf8.encode(verifier)).toString(),
              'native': !kIsWeb,
              'device_name': defaultDeviceName(),
              'select_account': retry,
            })
            .timeout(_initLimit);
        if (attempt != _attempt) return;
        proof = {'transaction_id': start['transaction_id'] as String, 'verifier': verifier};
        final url = start['authorization_url'] as String;
        if (kIsWeb) {
          oidc.redirect(url, proof);
          return;
        }
        final uri = Uri.parse(url);
        if (!['http', 'https'].contains(uri.scheme) ||
            !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
          throw ApiException(0, currentMessages.authBrowserFailed);
        }
        if (attempt != _attempt) return;
        confirmation = start['confirmation'] as String;
        _set(AppStage.login);
      }
      if (!proof.containsKey('verifier')) throw ApiException(403, currentMessages.authExpired);
      var failures = 0;
      while (attempt == _attempt) {
        final Map<String, dynamic> result;
        try {
          final exchange = client.oidc('exchange', proof);
          result = await exchange.timeout(_initLimit);
          failures = 0;
        } on ApiException catch (e) {
          // Switching to the browser can interrupt a native connection.
          if (kIsWeb || e.status != 0 || ++failures > 2) rethrow;
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        if (attempt != _attempt) return;
        switch (result['status']) {
          case 'pending':
            await Future<void>.delayed(const Duration(seconds: 1));
          case 'setup':
            setupTicket = result['setup_ticket'] as String;
            confirmation = null;
            return _set(AppStage.setup);
          case 'signed_in':
            return await signedIn(result['token'] as String);
          default:
            throw ApiException(0, currentMessages.authInvalidResponse);
        }
      }
    } catch (e) {
      if (attempt != _attempt) return;
      confirmation = null;
      error = e is ApiException ? e.message : currentMessages.authFailed;
      _set(AppStage.login);
    } finally {
      if (attempt != _attempt && proof != null && !kIsWeb) {
        try {
          await client.oidc('cancel', proof).timeout(_initLimit);
        } catch (_) {}
      }
    }
  }

  void cancelOidc() {
    if (isConnect) return;
    _attempt++;
    confirmation = null;
    signedOut = true;
    _set(AppStage.login);
  }

  // SharedPreferences updates several keys asynchronously. Keep writes in
  // order even if an earlier caller timed out or signed out mid-save.
  Future<void> _writes = Future.value();
  Future<void> _persist(CoreConfig? next) {
    if (next != null) _requireDirect(next);
    final write = _writes.then((_) => next == null ? _store.clear() : _store.save(next));
    _writes = write.catchError((Object _) {});
    return write.timeout(_initLimit);
  }
}
