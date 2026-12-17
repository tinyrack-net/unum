import 'package:shared_preferences/shared_preferences.dart';

import 'core_client.dart';

/// Persists the core connection settings.
///
/// The token is stored in shared preferences for now. Move it to the
/// platform keychain together with the vault work.
class SettingsStore {
  static const _urlKey = 'core.url';
  static const _tokenKey = 'core.token';

  Future<CoreConfig?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString(_urlKey);
    final token = prefs.getString(_tokenKey);
    if (url == null || token == null) return null;
    return CoreConfig(baseUrl: url, token: token);
  }

  Future<void> save(CoreConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_urlKey, config.baseUrl);
    await prefs.setString(_tokenKey, config.token);
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_urlKey);
    await prefs.remove(_tokenKey);
  }
}
