part of 'capsules_page.dart';

/// Accept only canonical declared HTTPS origins, not fetch scopes or page input.
List<String> _loginAddresses(List<String> origins, String? loginUrl) {
  bool allowed(String url) {
    if (RegExp(r'[\x00-\x20\\]').hasMatch(url)) return false;
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.isScheme('https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        origins.contains(uri.origin) &&
        (url == uri.origin || url.startsWith('${uri.origin}/'));
  }

  if (!origins.every((origin) => allowed(origin) && Uri.parse(origin).origin == origin)) return [];
  return {if (loginUrl != null && allowed(loginUrl)) loginUrl, origins.first}.toList();
}
