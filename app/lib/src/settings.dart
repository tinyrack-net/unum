import 'l10n/localization.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core_client.dart';

/// Persists the server address and the session token.
///
/// The token is stored in shared preferences for now. Move it to the
/// platform keychain together with the vault work.
class SettingsStore {
  static const _urlKey = 'core.url';
  static const _legacyHostKey = 'core.local';
  static const _tokenKey = 'core.token';

  Future<CoreConfig?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString(_urlKey);
    // Never replay a former bundled server token against a new loopback process.
    if (url == null || prefs.getBool(_legacyHostKey) == true) return null;
    return CoreConfig(baseUrl: url, token: prefs.getString(_tokenKey));
  }

  Future<void> save(CoreConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    // Invalidate the old login before changing its destination.
    if (config.token == null || prefs.getString(_urlKey) != config.baseUrl) {
      await prefs.remove(_tokenKey);
    }
    await prefs.setString(_urlKey, config.baseUrl);
    if (config.token case final token?) await prefs.setString(_tokenKey, token);
    await prefs.remove(_legacyHostKey);
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_urlKey);
    await prefs.remove(_tokenKey);
    await prefs.remove(_legacyHostKey);
  }
}

/// On the web the client is served by the server itself, so its origin is
/// the server address.
String? webOrigin() => kIsWeb ? Uri.base.origin : null;

String defaultDeviceName([AppLocalizations? messages]) {
  final l = messages ?? currentMessages;
  if (kIsWeb) return l.commonWebBrowser;
  return switch (defaultTargetPlatform) {
    TargetPlatform.android => 'Android',
    TargetPlatform.iOS => 'iPhone',
    TargetPlatform.macOS => 'Mac',
    TargetPlatform.windows => 'Windows PC',
    TargetPlatform.linux => 'Linux PC',
    TargetPlatform.fuchsia => l.commonDevice,
  };
}
