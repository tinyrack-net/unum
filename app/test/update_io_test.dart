import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unum_app/src/device/update_io.dart';
import 'package:unum_app/src/device/update_release.dart';

void main() {
  test('installer opt-in requires GitHub setup and an explicit setting in its section', () {
    const section = '[Unum]\r\nInstaller=github\r\n';
    expect(installerSettings(section), (setup: true, automatic: false));
    expect(installerSettings('${section}AutomaticUpdates=1'), (setup: true, automatic: true));
    for (final ini in [
      '',
      '[Unum]\nAutomaticUpdates=1',
      '${section}AutomaticUpdates=0',
      '${section}AutomaticUpdates=true',
      '$section[Other]\nAutomaticUpdates=1',
    ]) {
      expect(installerSettings(ini).automatic, isFalse);
    }
  });

  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp("unum & 'test ");
  });
  tearDown(() async => temp.delete(recursive: true));

  test('target mismatch leaves the process running and unrelated files intact', () async {
    final file = await File(p.join(temp.path, 'asset')).writeAsString('fixture');
    var quit = false;
    await expectLater(
      install(file, Platform.isWindows ? UpdateTarget.mac : UpdateTarget.windowsPortable, () async {
        quit = true;
      }),
      throwsStateError,
    );
    expect(quit, isFalse);
    expect(await file.exists(), isTrue);
  });

  test('portable preflight rejects incomplete bundles, empty assets and non-executables', () async {
    for (final name in [
      'unum.exe',
      'unum-updater.exe',
      'unum-server.exe',
      'envd.exe',
      'data/app.so',
      'data/icudtl.dat',
      'web/index.html',
      'web/main.dart.js',
      'web/flutter_bootstrap.js',
      'flutter_windows.dll',
      'browser/bootstrap.exe',
      'browser/unum_browser.dll',
      'browser/libcef.dll',
      'browser/chrome_elf.dll',
      'browser/icudtl.dat',
      'browser/resources.pak',
      'browser/v8_context_snapshot.bin',
    ]) {
      final file = await File(p.join(temp.path, name)).create(recursive: true);
      await file.writeAsString('MZ fixture');
    }
    await checkBundle(temp.path, mac: false);
    for (final entry in {
      'envd.exe': 'text',
      'data/app.so': '',
      'web/main.dart.js': null,
      'browser/libcef.dll': null,
      'browser/bootstrap.exe': 'text',
    }.entries) {
      final file = File(p.join(temp.path, entry.key));
      if (entry.value == null) {
        await file.delete();
      } else {
        await file.writeAsString(entry.value!);
      }
      await expectLater(checkBundle(temp.path, mac: false), throwsFormatException);
      await file.writeAsString('MZ fixture');
    }
  });

  for (final fail in [false, true]) {
    test(
      'AppImage helper waits for exit, ${fail ? 'restores and launches original on failure' : 'launches new image'}',
      () async {
        final stage = await Directory(p.join(temp.path, 'stage')).create();
        final app = File(p.join(temp.path, 'test.AppImage'));
        final next = File(p.join(stage.path, 'Unum.AppImage'));
        for (final image in [app, next]) {
          await image.writeAsString(
            '#!/bin/sh\necho ${image == app ? 'old' : 'new'} >> launched\nexit ${image == next && fail ? 1 : 0}\n',
          );
          expect((await Process.run('/bin/chmod', ['755', image.path])).exitCode, 0);
        }
        final parent = await Process.start('/bin/sh', ['-c', 'read token']);
        final helper = Process.run('/bin/sh', [
          '-c',
          unixUpdateScript,
          'unum',
          '${parent.pid}',
          app.path,
          stage.path,
          'linux',
        ], workingDirectory: temp.path);
        try {
          final ready = File(p.join(stage.path, 'ready'));
          for (var i = 0; i < 100 && !await ready.exists(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(await ready.exists(), isTrue);
          expect(await app.readAsString(), contains('echo old'));
        } finally {
          await parent.stdin.close();
          await parent.exitCode;
        }
        final result = await helper.timeout(const Duration(seconds: 10));
        expect(result.exitCode, fail ? 1 : 0, reason: result.stderr.toString());
        expect(await File(p.join(temp.path, 'launched')).readAsLines(), fail ? ['new', 'old'] : ['new']);
        expect(await app.readAsString(), contains(fail ? 'echo old' : 'echo new'));
      },
      skip: !Platform.isLinux,
    );
  }
}
