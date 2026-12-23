import 'package:crypto/crypto.dart';

import 'update_manifest.dart';

enum UpdateTarget { android, appImage, mac, windowsSetup, windowsPortable }

String updateSuffix(UpdateTarget target, String arch) => switch (target) {
  UpdateTarget.android => 'android-universal.apk',
  UpdateTarget.mac => 'darwin-arm64.dmg',
  UpdateTarget.appImage => 'linux-$arch.AppImage',
  UpdateTarget.windowsSetup => 'windows-$arch-setup.exe',
  UpdateTarget.windowsPortable => 'windows-$arch.zip',
};

class UpdateRelease {
  const UpdateRelease(this.version, this.url, this.size, this.hash);
  final String version;
  final Uri url;
  final int size;
  final String hash;

  static String? _stableVersion(Map<String, dynamic> json) {
    if (json['draft'] != false || json['prerelease'] != false) return null;
    final tag = json['tag_name'] as String;
    return RegExp(r'^v\d+\.\d+\.\d+$').hasMatch(tag) ? tag.substring(1) : null;
  }

  static int _compare(String a, String b) {
    final left = a.split('.');
    final right = b.split('.');
    for (var i = 0; i < 3; i++) {
      final diff = int.parse(left[i]).compareTo(int.parse(right[i]));
      if (diff != 0) return diff;
    }
    return 0;
  }

  // Unum publishes increasing stable versions. Walk newer pages first, not
  // just /latest: platform packages can finish after the next server ships.
  static Future<UpdateRelease?> newest(
    String installed,
    String suffix,
    Future<List<Map<String, dynamic>>> Function(int page) fetchPage,
  ) async {
    final current = installed.split('+').first;
    for (var page = 1; ; page++) {
      final releases = await fetchPage(page);
      final stable = <({String version, Map<String, dynamic> json})>[
        for (final json in releases)
          if (_stableVersion(json) case final version?) (version: version, json: json),
      ]..sort((a, b) => _compare(b.version, a.version));
      for (final item in stable) {
        if (_compare(item.version, current) <= 0) return null;
        final update = _asset(item.json, item.version, suffix);
        if (update != null) return update;
      }
      if (releases.length < pageSize) return null;
    }
  }

  static const pageSize = 30;

  static UpdateRelease? parse(Map<String, dynamic> json, String installed, String suffix) {
    final version = _stableVersion(json);
    if (version == null || _compare(version, installed.split('+').first) <= 0) return null;
    return _asset(json, version, suffix);
  }

  static UpdateRelease? _asset(Map<String, dynamic> json, String version, String suffix) {
    final tag = 'v$version';
    final name = 'unum-$version-$suffix';
    final url = Uri.https('github.com', '/tinyrack-net/unum/releases/download/$tag/$name');
    // A server release can be published before this platform's upload finishes.
    final matches = (json['assets'] as List).where((a) => a['name'] == name).toList();
    if (matches.isEmpty) return null;
    final asset = matches.single;
    if (asset['state'] != 'uploaded') return null;
    final digest = asset['digest'] as String;
    final size = asset['size'] as int;
    if (!RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest) ||
        asset['browser_download_url'] != url.toString() ||
        size <= 0 ||
        size > 512 * 1024 * 1024) {
      throw const FormatException('Invalid release metadata');
    }
    return UpdateRelease(version, url, size, digest.substring(7));
  }

  Future<void> verify(Stream<List<int>> bytes) async {
    var length = 0;
    final digest = await sha256
        .bind(
          bytes.map((chunk) {
            length += chunk.length;
            return chunk;
          }),
        )
        .single;
    if (size != length || digest.toString() != hash) throw const FormatException('Invalid release file');
  }
}

/// Authenticate metadata before unattended download; [UpdateRelease.verify]
/// must still check the downloaded bytes before installation.
Future<void> verifyUnattended(UpdateRelease release) => verifyUpdateManifest(
  publicKey: const String.fromEnvironment('UNUM_UPDATE_PUBLIC_KEY'),
  asset: release.url,
  version: release.version,
  digest: release.hash,
);
