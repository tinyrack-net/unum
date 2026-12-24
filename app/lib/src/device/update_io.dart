import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'update_cpu_stub.dart' if (dart.library.ffi) 'update_cpu.dart';
import 'update_release.dart';

const _android = MethodChannel('net.tinyrack.unum/updates');
final _root = p.dirname(Platform.resolvedExecutable);
final _macApp = p.dirname(p.dirname(_root));

// Both keys must come from the installer section. Legacy setups have no seed.
@visibleForTesting
({bool setup, bool automatic}) installerSettings(String ini) {
  var section = false;
  final values = <String, String>{};
  for (final line in const LineSplitter().convert(ini)) {
    final text = line.trim().toLowerCase();
    if (text.startsWith('[')) section = text == '[unum]';
    final i = text.indexOf('=');
    if (section && i > 0) values[text.substring(0, i).trim()] = text.substring(i + 1).trim();
  }
  final setup = values['installer'] == 'github';
  return (setup: setup, automatic: setup && values['automaticupdates'] == '1');
}

Future<({bool setup, bool automatic})> _settings() async {
  final ini = File(p.join(_root, 'distribution.ini'));
  if (!Platform.isWindows || !await ini.exists()) return (setup: false, automatic: false);
  final bytes = await ini.readAsBytes();
  // Windows profile APIs preserve UTF-16LE for Unicode INI files.
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xfe && bytes.length.isEven) {
    return installerSettings(
      String.fromCharCodes(bytes.buffer.asUint16List(bytes.offsetInBytes + 2, bytes.length ~/ 2 - 1)),
    );
  }
  return installerSettings(utf8.decode(bytes));
}

Future<bool> installerAutomaticDefault() async {
  try {
    return (await _settings()).automatic && !await File(p.join(_root, 'portable.txt')).exists();
  } on IOException {
    return false;
  } on FormatException {
    return false;
  }
}

Future<bool> _portableMarker(String root) async {
  final marker = File(p.join(root, 'portable.txt'));
  return await marker.exists() && (await marker.readAsString()).trim() == 'GitHub portable distribution';
}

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
    if (p.dirname(_root) == _root || p.basename(Platform.resolvedExecutable).toLowerCase() != 'unum.exe') {
      return null;
    }
    if (await File(p.join(_root, 'distribution.ini')).exists()) {
      if (await File(p.join(_root, 'portable.txt')).exists()) return null;
      return (await _settings()).setup ? UpdateTarget.windowsSetup : null;
    }
    if (await _portableMarker(_root)) return UpdateTarget.windowsPortable;
  }
  return null;
}

Future<UpdateRelease?> latest(UpdateTarget target) async {
  final info = await PackageInfo.fromPlatform();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final suffix = updateSuffix(target, target == UpdateTarget.android ? '' : updateCpu);
    return await UpdateRelease.newest(info.version, suffix, (page) async {
      final request = await client.getUrl(
        Uri.https('api.github.com', '/repos/tinyrack-net/unum/releases', {
          'per_page': '${UpdateRelease.pageSize}',
          'page': '$page',
        }),
      );
      final response = await request.close().timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) throw const HttpException('Release check failed');
      final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
      return (jsonDecode(body) as List).cast<Map<String, dynamic>>();
    }).timeout(const Duration(seconds: 45));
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
    if (target == UpdateTarget.android) {
      if (await file.exists()) await file.delete();
    } else {
      await _cleanup(folder);
    }
    rethrow;
  } finally {
    client.close(force: true);
  }
}

Future<void> _run(String command, List<String> args) async {
  final result = await Process.run(command, args);
  if (result.exitCode != 0) throw ProcessException(command, args, 'Update failed', result.exitCode);
}

Future<void> _cleanup(Directory stage) async {
  try {
    await stage.delete(recursive: true);
  } on FileSystemException {
    // Never mask a preparation error with a temporary file cleanup failure.
  }
}

@visibleForTesting
Future<void> checkBundle(String root, {required bool mac}) async {
  final bin = mac ? 'Contents/MacOS/' : '';
  final web = mac ? 'Contents/Resources/web' : 'web';
  for (final name in [
    for (final program in ['unum', 'unum-server', 'envd'])
      mac ? '$bin${program == 'unum' ? 'Unum' : program}' : '$program.exe',
    if (!mac) ...['unum-updater.exe', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat'],
    if (mac) ...[
      'Contents/Helpers/Unum Browser.app/Contents/MacOS/Unum Browser',
      'Contents/Helpers/Unum Browser.app/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework',
    ] else ...[
      'browser/bootstrap.exe',
      'browser/unum_browser.dll',
      'browser/libcef.dll',
      'browser/chrome_elf.dll',
      'browser/icudtl.dat',
      'browser/resources.pak',
      'browser/v8_context_snapshot.bin',
    ],
    '$web/index.html',
    '$web/main.dart.js',
    '$web/flutter_bootstrap.js',
  ]) {
    final path = p.join(root, name);
    if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file ||
        await File(path).length() == 0) {
      throw FormatException('Incomplete bundle: $name');
    }
    if (name.endsWith('.exe') && !await _isWindowsExecutable(File(path))) {
      throw FormatException('Invalid executable: $name');
    }
    if (mac && name.startsWith(bin)) await _run('/bin/test', ['-x', path]);
  }
}

Future<void> _prepareMac(File file, Directory stage) async {
  final mount = await file.parent.createTemp('mount-');
  final next = p.join(stage.path, 'Unum.app');
  await _run('/usr/bin/hdiutil', ['attach', '-readonly', '-nobrowse', '-mountpoint', mount.path, file.path]);
  try {
    await _run('/usr/bin/ditto', [p.join(mount.path, 'Unum.app'), next]);
    await checkBundle(next, mac: true);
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
}

Future<void> install(File file, UpdateTarget target, Future<void> Function() quit) async {
  if (target == UpdateTarget.android) {
    if (await detectTarget() != target) throw StateError('Installation changed');
    await _android.invokeMethod<void>('install');
    return;
  }
  try {
    if (await detectTarget() != target) throw StateError('Installation changed');
    await _installDesktop(file, target, quit);
  } catch (_) {
    await discardUpdateDownload(file);
    rethrow;
  }
}

Future<void> discardUpdateDownload(File file) async {
  if (!p.basename(file.parent.path).startsWith('unum-update-')) return;
  try {
    if (await file.exists()) await file.delete();
    await file.parent.delete(); // Never recurse into a possibly mounted DMG.
  } on FileSystemException {
    // Best effort only.
  }
}

Future<bool> _isWindowsExecutable(File file) async {
  final input = await file.open();
  try {
    // Inno runs as a native Windows executable, never a script or archive.
    return await input.readByte() == 0x4d && await input.readByte() == 0x5a;
  } finally {
    await input.close();
  }
}

Future<void> _installDesktop(File file, UpdateTarget target, Future<void> Function() quit) async {
  final destination = switch (target) {
    UpdateTarget.appImage => Platform.environment['APPIMAGE']!,
    UpdateTarget.mac => _macApp,
    _ => _root,
  };
  // Never run the updater from the bundle it is about to replace.
  final setup = target == UpdateTarget.windowsSetup;
  final parent = Directory(p.dirname(destination));
  final stage = await parent.createTemp('.unum-');
  try {
    switch (target) {
      case UpdateTarget.android:
        throw StateError('Unexpected mobile target');
      case UpdateTarget.appImage:
        final next = await file.copy(p.join(stage.path, 'Unum.AppImage'));
        await _run('/bin/chmod', ['755', next.path]);
        await _run(next.path, ['--appimage-version']);
      case UpdateTarget.windowsSetup:
        if (p.extension(file.path).toLowerCase() != '.exe' || !await _isWindowsExecutable(file)) {
          throw const FormatException('Invalid installer');
        }
      case UpdateTarget.windowsPortable:
        final next = await Directory(p.join(stage.path, 'next')).create();
        await _run(p.join(_system, 'tar.exe'), ['-xf', file.path, '-C', next.path]);
        if (!await _portableMarker(next.path) || await File(p.join(next.path, 'distribution.ini')).exists()) {
          throw const FormatException('Invalid portable distribution');
        }
        await checkBundle(next.path, mac: false);
      case UpdateTarget.mac:
        await _prepareMac(file, stage);
    }
    if (!setup) await discardUpdateDownload(file);
    await _startUpdateHelper(stage, destination, file, setup);
    await quit();
  } catch (_) {
    // quitApp exits the process on success. Removing the readiness marker
    // cancels a waiting helper if shutdown throws instead.
    final marker = File(p.join(stage.path, 'ready'));
    if (await marker.exists()) await marker.delete();
    await _cleanup(stage);
    rethrow;
  }
}

String get _system => p.join(Platform.environment['SystemRoot']!, 'System32');

Future<Directory> _updateState() async {
  final dir = await getApplicationSupportDirectory();
  return Directory(p.join(dir.path, 'updates')).create(recursive: true);
}

// Record only stage, error type and numeric codes. URLs can carry signed query parameters.
Future<void> logWindowsUpdateFailure(String stage, Object error) async {
  try {
    final state = await _updateState();
    final code = switch (error) {
      FileSystemException e => e.osError?.errorCode,
      SocketException e => e.osError?.errorCode,
      ProcessException e => e.errorCode,
      _ => null,
    };
    await File(p.join(state.path, 'update.log')).writeAsString(
      '${DateTime.now().toUtc()} $stage ${error.runtimeType} ${code ?? '-'}\n',
      mode: FileMode.append,
    );
  } catch (_) {
    // A full or inaccessible disk must not suppress the user-facing error.
  }
}

// Called after the first rendered frame, including hidden tray launches. No
// arbitrary write paths from args/environment: the reply belongs to this PID.
Future<String?> takeWindowsUpdateFailure() async {
  if (!Platform.isWindows) return null;
  final state = await _updateState();
  final ticket = Platform.environment['UNUM_CONFIRM_UPDATE'];
  if (ticket != null && RegExp(r'^\.unum-[a-zA-Z0-9_-]+$').hasMatch(ticket)) {
    final version = (await PackageInfo.fromPlatform()).version.split('+').first;
    final reply = File(p.join(state.path, 'started-$ticket-$pid'));
    await File('${reply.path}.tmp').writeAsString(version);
    await File('${reply.path}.tmp').rename(reply.path);
  }
  final failure = File(p.join(state.path, 'failure'));
  if (!await failure.exists()) return null;
  final result = await failure.readAsString();
  await failure.delete();
  return result;
}

Future<void> _startUpdateHelper(Directory stage, String destination, File file, bool setup) async {
  final hidden = WidgetsBinding.instance.lifecycleState == AppLifecycleState.hidden;
  final ready = File(p.join(stage.path, 'ready'));
  if (Platform.isWindows) {
    final version = RegExp(r'^unum-(\d+\.\d+\.\d+)-windows-').firstMatch(p.basename(file.path))?.group(1);
    if (version == null) throw const FormatException('Missing package version');
    final state = await _updateState();
    final helper = await File(p.join(destination, 'unum-updater.exe'))
        .copy(p.join(state.path, 'unum-updater.exe'));
    await Process.start(
      helper.path,
      ['$pid', destination, stage.path, version, hidden ? 'hidden' : 'visible', if (setup) file.path],
      mode: ProcessStartMode.detached,
      workingDirectory: stage.parent.path,
    );
  } else {
    await Process.start(
      '/bin/sh',
      [
        '-c',
        unixUpdateScript,
        'unum',
        '$pid',
        destination,
        stage.path,
        Platform.operatingSystem,
        if (hidden) '--hidden',
      ],
      mode: ProcessStartMode.detached,
      workingDirectory: stage.parent.path,
    );
  }
  final rejected = File(p.join(stage.path, 'rejected'));
  final watch = Stopwatch()..start();
  while (!await ready.exists()) {
    if (await rejected.exists()) throw StateError('Update preflight failed');
    if (watch.elapsed > const Duration(seconds: 15)) throw StateError('Update helper did not start');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

@visibleForTesting
const unixUpdateScript = r'''
set -eu
app=$2
stage=$3
unset APPIMAGE APPDIR ARGV0 OWD
if [ "$4" = macos ]; then
  next=$stage/Unum.app
  old=$stage/old.app
else
  next=$stage/Unum.AppImage
  old=$stage/old.AppImage
fi
launch() {
  if [ "$4" = macos ]; then
    /usr/bin/open "$app"
  else
    if [ "${5:-}" = --hidden ]; then "$app" --hidden & else "$app" & fi
    child=$!
    sleep 2
    kill -0 "$child" 2>/dev/null || wait "$child"
  fi
}
[ -e "$next" ] && [ -e "$app" ] || exit 1
: > "$stage/ready"
remaining=120
while kill -0 "$1" 2>/dev/null; do
  [ -f "$stage/ready" ] && [ "$remaining" -gt 0 ] || exit 1
  remaining=$((remaining - 1))
  sleep 1
done
[ -f "$stage/ready" ] || exit 1
if [ "$4" = macos ]; then
  /bin/mv "$app" "$old" || { launch "$@"; exit 1; }
else
  /bin/ln "$app" "$old" 2>/dev/null || /bin/cp -p "$app" "$old" || { launch "$@"; exit 1; }
fi
if /bin/mv -f "$next" "$app"; then
  if launch "$@"; then
    /bin/rm -rf "$old"
    /bin/rm "$stage/ready"
    /bin/rmdir "$stage"
    exit 0
  fi
  /bin/mv "$app" "$next"
elif [ "$4" != macos ]; then
  launch "$@"
  exit 1
fi
/bin/mv -f "$old" "$app"
launch "$@"
exit 1
''';
