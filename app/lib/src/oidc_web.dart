import 'dart:convert';

import 'package:web/web.dart' as web;

const _key = 'agent.oidc';
void redirect(String url, Map<String, String> proof) {
  final uri = Uri.base;
  final from = uri.queryParameters['from'] ?? uri.path;
  web.window.sessionStorage.setItem(_key, jsonEncode({...proof, 'from': from}));
  web.window.location.replace(url);
}

// Capture the fragment before GoRouter starts, then remove it from history.
Map<String, String>? takeCallback() {
  final uri = Uri.base;
  if (!uri.fragment.startsWith('oidc=')) return null;
  final storage = web.window.sessionStorage;
  final raw = storage.getItem(_key);
  storage.removeItem(_key);
  final proof = raw == null ? <String, String>{} : (jsonDecode(raw) as Map).cast<String, String>();
  final from = Uri.tryParse(proof.remove('from') ?? '');
  final path = from != null && !from.hasAuthority && !from.hasScheme && from.path.startsWith('/')
      ? from.toString()
      : '/';
  web.window.history.replaceState(null, '', path);
  return {...proof, 'code': uri.fragment.substring(5)};
}
