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

  static UpdateRelease? parse(Map<String, dynamic> json, String installed, String suffix) {
    if (json['draft'] != false || json['prerelease'] != false) return null;
    final tag = json['tag_name'] as String;
    if (!RegExp(r'^v\d+\.\d+\.\d+$').hasMatch(tag)) return null;
    final version = tag.substring(1);
    final current = installed.split('+').first.split('.').map(int.parse).toList();
    final next = version.split('.').map(int.parse).toList();
    if (current.length != 3) return null;
    for (var i = 0; i < 3; i++) {
      if (next[i] > current[i]) break;
      if (next[i] < current[i] || i == 2) return null;
    }
    final name = 'unum-$version-$suffix';
    final url = Uri.https('github.com', '/tinyrack-net/unum/releases/download/$tag/$name');
    // A server release can be published before this platform's upload finishes.
    final matches = (json['assets'] as List).where((a) => a['name'] == name).toList();
    if (matches.isEmpty) return null;
    final asset = matches.single;
    if (asset['state'] != null && asset['state'] != 'uploaded') return null;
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
