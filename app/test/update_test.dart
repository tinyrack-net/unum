import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/device/update_release.dart';
import 'package:unum_app/src/device/updates.dart';

void main() {
  const suffix = 'linux-amd64.AppImage';
  const name = 'unum-0.10.0-$suffix';
  const url = 'https://github.com/tinyrack-net/unum/releases/download/v0.10.0/$name';
  final asset = {
    'name': name,
    'state': 'uploaded',
    'browser_download_url': url,
    'digest': 'sha256:${sha256.convert([1, 2])}',
    'size': 2,
  };
  final release = {
    'draft': false,
    'prerelease': false,
    'tag_name': 'v0.10.0',
    'assets': [asset],
  };
  Map<String, dynamic> build(String version, String target, {String state = 'uploaded'}) {
    final file = 'unum-$version-$target';
    return {
      ...release,
      'tag_name': 'v$version',
      'assets': [
        {
          ...asset,
          'name': file,
          'state': state,
          'browser_download_url': 'https://github.com/tinyrack-net/unum/releases/download/v$version/$file',
        },
      ],
    };
  }

  test('each platform sees only its newest uploaded stable package', () async {
    const setup = 'windows-amd64-setup.exe';
    const portable = 'windows-amd64.zip';
    final feed = [
      {...build('0.1.21', setup), 'draft': true},
      {...build('0.1.20', setup), 'prerelease': true},
      build('0.1.19', 'windows-arm64-setup.exe'),
      build('0.1.18', portable),
      build('0.1.17', setup),
      build('0.1.9', setup),
    ];
    Future<UpdateRelease?> check(String version, String target) =>
        UpdateRelease.newest(version, target, (_) async => feed);
    expect(await check('0.1.17+18', setup), isNull);
    expect((await check('0.1.14', setup))?.version, '0.1.17');
    expect((await check('0.1.14', portable))?.version, '0.1.18');
    expect(await check('0.1.14', suffix), isNull);
    feed[3] = build('0.1.18', setup, state: 'starter');
    expect(await check('0.1.17', setup), isNull);
    feed[3] = build('0.1.18', setup);
    expect((await check('0.1.17', setup))?.version, '0.1.18');
  });

  test('continue across pages of server releases, stopping at installed version', () async {
    final servers = List.generate(UpdateRelease.pageSize, (i) => build('1.0.$i', 'compose.tar.gz'));
    final update = await UpdateRelease.newest(
      '0.9.0',
      suffix,
      (page) async => page == 1 ? servers : [release],
    );
    expect(update?.version, '0.10.0');
    expect(
      await UpdateRelease.newest('1.0.0', suffix, (page) async {
        expect(page, 1);
        return servers;
      }),
      isNull,
    );
  });

  test('bad uploaded metadata is an error, not a fallback or no update', () async {
    final bad = build('0.11.0', suffix);
    (bad['assets'] as List).single['digest'] = '';
    await expectLater(
      UpdateRelease.newest('0.9.0', suffix, (_) async => [release, bad]),
      throwsFormatException,
    );
  });

  test('default builds never poll', () => expect(updatesEnabled, isFalse));
  test('stable upgrades only, numerical comparison, ignore build number', () {
    expect(UpdateRelease.parse(release, '0.9.9+2', suffix)?.version, '0.10.0');
    for (final version in ['0.10.0', '0.10.1', '1.0.0']) {
      expect(UpdateRelease.parse(release, version, suffix), isNull);
    }
    for (final flag in ['draft', 'prerelease']) {
      expect(UpdateRelease.parse({...release, flag: true}, '0.1.0', suffix), isNull);
    }
    expect(UpdateRelease.parse({...release, 'tag_name': 'v0.11.0-beta'}, '0.1.0', suffix), isNull);
  });
  test('server-first release becomes available only after the platform upload', () {
    UpdateRelease? check(List<Object> assets) =>
        UpdateRelease.parse({...release, 'assets': assets}, '0.1.0', suffix);
    final assets = <Object>[];
    expect(check(assets), isNull);
    assets.add({'name': 'unum-0.10.0-compose.tar.gz'});
    expect(check(assets), isNull);
    assets.add({'name': 'unum-0.10.0-linux-arm64.AppImage'});
    expect(check(assets), isNull);
    expect(
      check([
        ...assets,
        {'name': name, 'state': 'starter'},
      ]),
      isNull,
    );
    expect(
      check([
        ...assets,
        {...asset, 'state': 'uploaded'},
      ])?.url.toString(),
      url,
    );
  });
  test('reject duplicate platform assets', () {
    expect(
      () => UpdateRelease.parse(
        {
          ...release,
          'assets': [asset, asset],
        },
        '0.1.0',
        suffix,
      ),
      throwsStateError,
    );
  });
  test('reject wrong release host, empty digest and invalid size', () {
    for (final change in [
      {'browser_download_url': 'https://example.org/$name'},
      {'digest': ''},
      {'size': -1},
    ]) {
      expect(
        () => UpdateRelease.parse(
          {
            ...release,
            'assets': [
              {...asset, ...change},
            ],
          },
          '0.1.0',
          suffix,
        ),
        throwsFormatException,
      );
    }
  });
  test('verify exact file length and SHA-256', () async {
    final next = UpdateRelease.parse(release, '0.1.0', suffix)!;
    await next.verify(
      Stream.fromIterable([
        [1],
        [2],
      ]),
    );
    for (final bytes in [
      [1],
      [2, 1],
      [1, 2, 3],
    ]) {
      await expectLater(next.verify(Stream.value(bytes)), throwsFormatException);
    }
  });
  test('choose the matching desktop bundle or universal APK', () {
    expect(updateSuffix(UpdateTarget.android, ''), 'android-universal.apk');
    expect(updateSuffix(UpdateTarget.mac, 'arm64'), 'darwin-arm64.dmg');
    expect(updateSuffix(UpdateTarget.windowsSetup, 'amd64'), 'windows-amd64-setup.exe');
    expect(updateSuffix(UpdateTarget.windowsPortable, 'arm64'), 'windows-arm64.zip');
    expect(updateSuffix(UpdateTarget.appImage, 'arm64'), 'linux-arm64.AppImage');
  });
}
