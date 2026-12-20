import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pinenacl/ed25519.dart';

const _limit = 64 * 1024;

Future<Map<String, dynamic>> _fetch(http.Client client, Uri url) async {
  for (var i = 0; i < 4; i++) {
    final response = await client.send(http.Request('GET', url)..followRedirects = false);
    if (response.isRedirect) {
      url = url.resolve(response.headers['location']!);
      if (url.scheme != 'https' ||
          url.port != 443 ||
          url.userInfo.isNotEmpty ||
          !{
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(url.host)) {
        throw const FormatException('Unexpected update manifest host');
      }
      await response.stream.listen(null).cancel();
      continue;
    }
    if (response.statusCode != 200) throw const FormatException('Update manifest unavailable');
    final bytes = BytesBuilder();
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > _limit) throw const FormatException('Update manifest too large');
      bytes.add(chunk);
    }
    return jsonDecode(utf8.decode(bytes.takeBytes())) as Map<String, dynamic>;
  }
  throw const FormatException('Too many update manifest redirects');
}

/// Authenticate the exact index produced by scripts/release/sign_updates.py.
/// The key must come from the installed client, never release metadata.
Future<void> verifyUpdateManifest({
  required String publicKey,
  required Uri asset,
  required String version,
  required String digest,
}) async {
  if (publicKey.isEmpty) throw StateError('Unattended updates are not provisioned');
  final key = base64Decode(publicKey);
  if (key.length != 32 || base64Encode(key) != publicKey || key.every((b) => b == 0)) {
    throw const FormatException('Invalid update public key');
  }
  final name = asset.pathSegments.last;
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) ||
      !name.startsWith('unum-$version-') ||
      asset != Uri.https('github.com', '/tinyrack-net/unum/releases/download/v$version/$name')) {
    throw const FormatException('Unexpected update asset');
  }
  final client = http.Client();
  final Map<String, dynamic> manifest;
  try {
    manifest = await _fetch(client, asset.resolve('release.json')).timeout(const Duration(seconds: 20));
  } finally {
    client.close();
  }
  final hashes = manifest['sha256'] as Map<String, dynamic>;
  if (manifest['version'] != version || hashes[name] != digest) {
    throw const FormatException('Update manifest mismatch');
  }
  final message = StringBuffer('unum-updates-v1\n$version\n');
  for (final filename in hashes.keys.toList()..sort()) {
    final hash = hashes[filename] as String;
    if (!RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(filename) || !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
      throw const FormatException('Invalid update manifest entry');
    }
    message.writeln('$hash  $filename');
  }
  final encoded = manifest['update_signature'];
  if (encoded is! String) throw const FormatException('Missing update signature');
  final signature = base64Decode(encoded);
  if (signature.length != 64 ||
      !VerifyKey(key).verify(signature: Signature(signature), message: utf8.encode(message.toString()))) {
    throw const FormatException('Invalid update signature');
  }
}
