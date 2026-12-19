import 'dart:convert';
import 'dart:io';

/// Registry-only discovery: even checking the home directory boots a guest.
class WslDistribution {
  const WslDistribution(this.id, this.name, this.version);
  final String id;
  final String name;
  final int version;

  static const _query = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$root = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
$items = @(if (Test-Path $root) {
  foreach ($key in Get-ChildItem $root) {
    if ($key.GetValue('State') -eq 1 -and $key.GetValue('DistributionName')) {
      @{id=$key.PSChildName; name=$key.GetValue('DistributionName'); version=$key.GetValue('Version')}
    }
  }
})
ConvertTo-Json -InputObject $items -Compress
''';

  static Future<List<WslDistribution>> discover() async {
    final root = Platform.environment['SystemRoot'];
    final result = await Process.run('$root\\System32\\WindowsPowerShell\\v1.0\\powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      _query,
    ], stdoutEncoding: utf8);
    if (result.exitCode != 0) {
      throw ProcessException('powershell.exe', [], result.stderr as String, result.exitCode);
    }
    return parse(result.stdout as String);
  }

  static List<WslDistribution> parse(String data) {
    const internal = {'docker-desktop', 'docker-desktop-data', 'rancher-desktop', 'rancher-desktop-data'};
    final result = <WslDistribution>[];
    for (final entry in jsonDecode(data) as List) {
      final name = entry['name'] as String;
      if (internal.contains(name.toLowerCase())) continue;
      final id = (entry['id'] as String).toLowerCase();
      if (!RegExp(r'^\{[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\}$').hasMatch(id)) continue;
      result.add(WslDistribution(id, name, entry['version'] as int? ?? 1));
    }
    return result..sort((a, b) => a.name.compareTo(b.name));
  }
}
