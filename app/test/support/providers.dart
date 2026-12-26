import 'package:unum_app/src/core_client.dart';

/// Wire form of one saved connection, with the fields every view carries.
Map<String, dynamic> providerJson(
  String id, {
  String? name,
  String kind = 'custom',
  String? preset,
  String key = 'none',
  Map<String, dynamic> extra = const {},
}) => {
  'id': id,
  'name': name ?? id,
  'kind': kind,
  'preset': ?preset,
  'base_url': 'https://example.test',
  'protocol': 'chat',
  'auth': 'bearer',
  'auth_header': '',
  'header_templates': <String, String>{},
  'extra_body': <String, dynamic>{},
  'model_overrides': <String, dynamic>{},
  'model_efforts': <String, dynamic>{},
  'automatic_windows': <String, dynamic>{},
  'key_source': key,
  'header_names': <String>[],
  ...extra,
};

LlmProviderView provider(
  String id, {
  String? name,
  String kind = 'custom',
  String? preset,
  String key = 'none',
  Map<String, dynamic> extra = const {},
}) => LlmProviderView.fromJson(
  providerJson(id, name: name, kind: kind, preset: preset, key: key, extra: extra),
);

Map<String, dynamic> providersJson(List<Map<String, dynamic>> providers, {(String, String)? model}) => {
  'presets': <Map<String, dynamic>>[],
  'providers': providers,
  if (model case (final provider, final id)) 'default_model': {'provider': provider, 'model': id},
};
