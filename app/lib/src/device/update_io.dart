import 'dart:convert';

import 'update_cpu_stub.dart' if (dart.library.ffi) 'update_cpu.dart';

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'update_release.dart';

const _android = MethodChannel('net.tinyrack.unum/updates');
final _root = p.dirname(Platform.resolvedExecutable);
final _macApp = p.dirname(p.dirname(_root));
Future<UpdateTarget?> detectTarget() async {
  if (Platform.isAndroid) {
    return await _android.invokeMethod<bool>('github') == true ? UpdateTarget.android : null;
  }
  if (Platform.isLinux) {
    final image = Platform.environment['APPIMAGE'];
    final mount = Platform.environment['APPDIR'];
    if (image == null || mount == null || !p.isAbsolute(image) || !p.isWithin(mount, _root)) return null;
    if (await FileSystemEntity.type(image, followLinks: false) != FileSystemEntityType.file) return null;
    return UpdateTarget.appImage;
  }
  if (Platform.isMacOS) {
    if (p.basename(_macApp) != 'Unum.app' ||
        _macApp.startsWith('/Volumes/') ||
        _macApp.contains('/AppTranslocation/')) {
      return null;
    }
    final attrs = await Process.run('/usr/bin/xattr', [_macApp]);
    if (attrs.exitCode != 0 || attrs.stdout.toString().contains('net.tinyrack.unum.distribution')) {
      return null;
    }
    for (final prefix in ['/opt/homebrew', '/usr/local']) {
      if (await Directory('$prefix/Caskroom/unum').exists()) return null;
    }
    return UpdateTarget.mac;
  }
  if (Platform.isWindows) {
    if (await File(p.join(_root, 'distribution.ini')).exists()) return UpdateTarget.windowsSetup;
    if (await File(p.join(_root, 'portable.txt')).exists()) return UpdateTarget.windowsPortable;
  }
  return null;
}

Future<UpdateRelease?> latest(UpdateTarget target) async {
  final info = await PackageInfo.fromPlatform();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(
      Uri.https('api.github.com', '/repos/tinyrack-net/unum/releases/latest'),
    );
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) throw const HttpException('Release check failed');
    final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
    return UpdateRelease.parse(
      jsonDecode(body) as Map<String, dynamic>,
      info.version,
      updateSuffix(target, target == UpdateTarget.android ? '' : updateCpu),
    );
  } finally {
    client.close(force: true);
  }
}

Future<bool> authorize(UpdateTarget target) async =>
    target != UpdateTarget.android || await _android.invokeMethod<bool>('authorize') == true;

Future<File> download(UpdateRelease release, UpdateTarget target, void Function(int) onPercent) async {
  final cache = await getTemporaryDirectory();
  final folder = target == UpdateTarget.android
      ? await Directory(p.join(cache.path, 'updates')).create(recursive: true)
      : await cache.createTemp('unum-update-');
  final file = File(
    p.join(folder.path, target == UpdateTarget.android ? 'update.apk' : release.url.pathSegments.last),
  );
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    var url = release.url;
    for (var i = 0; i < 4; i++) {
      final request = await client.getUrl(url);
      request.followRedirects = false;
      final response = await request.close().timeout(const Duration(seconds: 30));
      if (response.isRedirect) {
        url = url.resolve(response.headers.value(HttpHeaders.locationHeader)!);
        if (url.scheme != 'https' ||
            !{
              'github.com',
              'release-assets.githubusercontent.com',
              'objects.githubusercontent.com',
            }.contains(url.host)) {
          throw const HttpException('Unexpected download host');
        }
        await response.drain<void>().timeout(const Duration(seconds: 10));
        continue;
      }
      if (response.statusCode != 200) throw const HttpException('Download failed');
      var total = 0, last = -1;
      await response
          .timeout(const Duration(seconds: 45))
          .map((chunk) {
            total += chunk.length;
            if (total > release.size) throw const FormatException('Unexpected download length');
            final percent = total * 100 ~/ release.size;
            if (percent != last) onPercent(last = percent);
            return chunk;
          })
          .pipe(file.openWrite());
      await release.verify(file.openRead());
      return file;
    }
    throw const HttpException('Too many redirects');
  } catch (_) {
    if (await file.exists()) await file.delete();
    rethrow;
  } finally {
    client.close(force: true);
  }
}

Future<void> _run(String command, List<String> args) async {
  final result = await Process.run(command, args);
  if (result.exitCode != 0) throw ProcessException(command, args, 'Update failed', result.exitCode);
}

Future<void> install(File file, UpdateTarget target, Future<void> Function() quit) async {
  if (await detectTarget() != target) throw StateError('Installation changed');
  switch (target) {
    case UpdateTarget.android:
      await _android.invokeMethod<void>('install');
      return;
    case UpdateTarget.appImage:
      final image = Platform.environment['APPIMAGE']!;
      final stage = await Directory(p.dirname(image)).createTemp('.unum-');
      try {
        final next = await file.copy(p.join(stage.path, 'Unum.AppImage'));
        await _run('/bin/chmod', ['755', next.path]);
        await next.rename(image);
        await file.parent.delete(recursive: true);
      } finally {
        await stage.delete(recursive: true);
      }
      await Process.start(
        '/bin/sh',
        [
          '-c',
          r'''
while kill -0 "$1" 2>/dev/null; do sleep 1; done
exec "$2"
''',
          'unum',
          '$pid',
          image,
        ],
        mode: ProcessStartMode.detached,
        workingDirectory: p.dirname(image),
      );
    case UpdateTarget.windowsSetup:
      await Process.start(file.path, ['/DIR=$_root'], mode: ProcessStartMode.detached);
    case UpdateTarget.windowsPortable:
      final stage = await Directory(p.dirname(_root)).createTemp('.unum-');
      final system = p.join(Platform.environment['SystemRoot']!, 'System32');
      await _run(p.join(system, 'tar.exe'), ['-xf', file.path, '-C', stage.path]);
      for (final name in ['unum.exe', 'unum-server.exe', 'envd.exe', 'portable.txt', 'web/index.html']) {
        if (!await File(p.join(stage.path, name)).exists()) throw const FormatException('Incomplete bundle');
      }
      final powershell = p.join(system, 'WindowsPowerShell', 'v1.0', 'powershell.exe');
      await Process.start(
        powershell,
        ['-NoProfile', '-NonInteractive', '-Command', _portable],
        environment: {'UNUM_PARENT': '$pid', 'UNUM_INSTALL': _root, 'UNUM_STAGE': stage.path},
        mode: ProcessStartMode.detached,
        workingDirectory: file.parent.path,
      );
    case UpdateTarget.mac:
      final mount = await file.parent.createTemp('mount-');
      final stage = await Directory(p.dirname(_macApp)).createTemp('.unum-');
      final next = p.join(stage.path, 'Unum.app');
      await _run('/usr/bin/hdiutil', [
        'attach',
        '-readonly',
        '-nobrowse',
        '-mountpoint',
        mount.path,
        file.path,
      ]);
      try {
        await _run('/usr/bin/ditto', [p.join(mount.path, 'Unum.app'), next]);
        await _run('/usr/bin/codesign', ['--verify', '--deep', '--strict', next]);
        await _run('/usr/sbin/spctl', ['--assess', '--type', 'execute', next]);
        final identity = await Process.run('/usr/bin/codesign', ['-d', '-r-', _macApp]);
        final requirement = RegExp(r'designated => (.+)')
            .firstMatch('${identity.stdout}\n${identity.stderr}')
            ?.group(1);
        if (identity.exitCode != 0 || requirement == null) throw StateError('Unknown signing identity');
        await _run('/usr/bin/codesign', ['--verify', '-R=$requirement', next]);
      } finally {
        await _run('/usr/bin/hdiutil', ['detach', mount.path]);
      }
      await Process.start(
        '/bin/sh',
        [
          '-c',
          r'''
while kill -0 "$1" 2>/dev/null; do sleep 1; done
/bin/mv "$2" "$3/old.app" || exit 1
if ! /bin/mv "$3/Unum.app" "$2"; then /bin/mv "$3/old.app" "$2"; fi
/usr/bin/open "$2"
''',
          'unum',
          '$pid',
          _macApp,
          stage.path,
        ],
        mode: ProcessStartMode.detached,
        workingDirectory: stage.path,
      );
  }
  await quit();
}

const _portable = r'''
$ErrorActionPreference = 'Stop'
$install = $env:UNUM_INSTALL
$backup = $env:UNUM_STAGE + '.old'
Wait-Process -Id $env:UNUM_PARENT -ErrorAction SilentlyContinue
Move-Item -LiteralPath $install -Destination $backup
try { Move-Item -LiteralPath $env:UNUM_STAGE -Destination $install }
catch { Move-Item -LiteralPath $backup -Destination $install }
Start-Process -FilePath (Join-Path $install 'unum.exe') -WorkingDirectory $install
''';
