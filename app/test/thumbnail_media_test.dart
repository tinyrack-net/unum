import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/files/thumbnail_media.dart';

final png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);
Uint8List word(int value, [Endian endian = Endian.big]) =>
    (ByteData(4)..setUint32(0, value, endian)).buffer.asUint8List();
Uint8List box(String type, List<int> data) =>
    Uint8List.fromList([...word(data.length + 8), ...type.codeUnits, ...data]);
Uint8List id3(List<int> data, {String mime = 'image/png'}) {
  final payload = [0, ...mime.codeUnits, 0, 3, 0, ...data];
  final frame = [...'APIC'.codeUnits, ...word(payload.length), 0, 0, ...payload];
  return Uint8List.fromList([...'ID3'.codeUnits, 3, 0, 0, ...word(frame.length), ...frame]);
}

Uint8List flac(List<int> data) {
  final payload = [
    ...word(3),
    ...word(9),
    ...'image/png'.codeUnits,
    ...Uint8List(20),
    ...word(data.length),
    ...data,
  ];
  return Uint8List.fromList([
    ...'fLaC'.codeUnits,
    ...word(34),
    ...Uint8List(34),
    ...word(0x86000000 + payload.length),
    ...payload,
  ]);
}

Uint8List movie(List<int> metadata) => Uint8List.fromList([
  ...box('ftyp', [...'mp42'.codeUnits, ...word(0)]),
  ...box('moov', metadata),
]);
Uint8List poster(List<int> data) {
  final cover = box('covr', box('data', [...word(14), ...word(0), ...data]));
  return movie(box('udta', box('meta', [...word(0), ...box('ilst', cover)])));
}

Uint8List wave() => Uint8List.fromList([
  ...'RIFF'.codeUnits,
  ...word(58, Endian.little),
  ...'WAVE'.codeUnits,
  ...'JUNK'.codeUnits,
  ...word(1, Endian.little),
  0,
  0,
  ...'fmt '.codeUnits,
  ...word(16, Endian.little),
  1,
  0,
  2,
  0,
  ...word(8000, Endian.little),
  ...word(32000, Endian.little),
  4,
  0,
  16,
  0,
  ...'data'.codeUnits,
  ...word(12, Endian.little),
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  128,
  0,
  64,
  0,
  0,
]);

Future<void> showTile(WidgetTester tester, FileSource file) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: TinyrackTheme.light(),
      home: Center(
        child: SizedBox(
          width: 96,
          height: 64,
          child: FileThumbnail(source: file, fallback: const Text('fallback')),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('waveform candidates exclude unrelated media and misnamed text', () {
    expect(supportsAudioWaveform('noext', 'audio/mpeg'), isTrue);
    expect(supportsAudioWaveform('track.mp3', 'text/plain'), isFalse);
    expect(supportsAudioWaveform('track.mp4', 'video/mp4'), isFalse);
    expect(supportsAudioWaveform('track.wav', 'application/octet-stream'), isFalse);
  });

  testWidgets('large media uses bounded ranges, not the cache or the original', (tester) async {
    final ranges = <int>[];
    var reads = 0, cached = 0;
    final file = FileSource(
      'track.wav',
      () async {
        reads++;
        return [];
      },
      size: 50000000,
      thumbnail: () async {
        cached++;
        return png;
      },
      prefix: (end) async {
        ranges.add(end);
        final bytes = Uint8List(end + 1)..setAll(0, wave());
        ByteData.sublistView(bytes)
          ..setUint32(4, 49999992, Endian.little)
          ..setUint32(50, 49999946, Endian.little);
        return http.Response.bytes(bytes, 206);
      },
    );
    await showTile(tester, file);
    expect(ranges, [4096, mediaHeaderLimit]);
    expect([reads, cached], [0, 0]);
    expect(find.textContaining('8000 Hz', findRichText: true), findsOneWidget);
    expect(find.text('fallback'), findsNothing);
  });

  testWidgets('cache before original, null falls back and playlists stay inert', (tester) async {
    final log = <String>[];
    for (final (name, mime) in [
      ('image.png', null),
      ('noext', 'image/jpeg'),
      ('movie.mp4', 'video/mp4'),
      ('list.m3u8', null),
      ('x.svg', 'image/svg+xml'),
    ]) {
      await showTile(
        tester,
        FileSource(
          name,
          () async {
            log.add(name);
            return utf8.encode('#EXTM3U\nhttps://example.invalid');
          },
          size: 32,
          mime: mime,
          thumbnail: () async {
            log.add('cache');
            return null;
          },
        ),
      );
      if (name == 'movie.mp4' || name == 'list.m3u8') expect(find.text('fallback'), findsOneWidget);
    }
    expect(log, ['cache', 'image.png', 'cache', 'noext', 'movie.mp4', 'list.m3u8', 'x.svg']);
  });

  testWidgets('cached raster and embedded art become a single still image', (tester) async {
    var reads = 0;
    for (final file in [
      FileSource(
        'huge.jpg',
        () async {
          reads++;
          return [];
        },
        size: 50000000,
        thumbnail: () async => png,
      ),
      for (final name in ['track.MP3', 'track.flac', 'track.aac', 'track.m4a'])
        FileSource(
          name,
          () async {
            reads++;
            return [];
          },
          mime: 'application/octet-stream',
          size: 3000000,
          thumbnail: () async => png,
        ),
      FileSource('song.mp3', () async => id3(png), size: id3(png).length, thumbnail: () async => null),
      FileSource.memory('film.mp4', poster(png)),
    ]) {
      await showTile(tester, file);
      for (var i = 0; i < 50 && find.byType(RawImage).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(find.byType(RawImage), findsOneWidget, reason: file.name);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image?.width, 1);
    }
    expect(reads, 0);
  });
  test('PCM peaks use signed little-endian samples across both channels after odd-sized chunks', () {
    final sample = mediaThumbnail(wave())!;
    expect(sample.peaks, [0, 1, .5]);
    expect(sample.details, '0:00 · 8000 Hz');
    expect(mediaThumbnail(wave()..[42] = 0), isNull);
  });
  test('ID3, FLAC and MP4 embedded art only; no links or arbitrary scans', () {
    for (final encode in [id3, flac, poster]) {
      expect(mediaThumbnail(encode(png))?.artwork, png);
      expect(mediaThumbnail(encode('https://example.invalid/x.png'.codeUnits)), isNull);
      expect(mediaThumbnail(encode('<svg/>'.codeUnits)), isNull);
    }
    expect(mediaThumbnail(id3(png, mime: '-->')), isNull);
    expect(mediaThumbnail(movie(box('mdat', png))), isNull);
  });
  test('read track dimensions and movie timescale, without decoding media', () {
    final metadata = movie([
      ...box('mvhd', [...Uint8List(12), ...word(1000), ...word(65000)]),
      ...box('trak', box('tkhd', [...Uint8List(76), ...word(1920 << 16), ...word(1080 << 16)])),
    ]);
    expect(mediaThumbnail(metadata)?.details, '1920 × 1080\n1:05');
    expect(mediaThumbnail(Uint8List.fromList([255, 251, 144, 100]))?.details, 'MP3\n44100 Hz');
  });
  test('Ogg and FLAC stream headers supply codec and sample rate without artwork', () {
    Uint8List ogg(List<int> packet) =>
        Uint8List.fromList([...'OggS'.codeUnits, 0, 2, ...Uint8List(20), 1, packet.length, ...packet]);
    final opus = ogg([...'OpusHead'.codeUnits, 1, 2, ...Uint8List(9)]);
    expect(mediaThumbnail(opus)?.details, 'Opus\n48 kHz');
    final vorbis = ogg([
      1,
      ...'vorbis'.codeUnits,
      ...word(0),
      2,
      ...word(44100, Endian.little),
      ...Uint8List(14),
    ]);
    expect(mediaThumbnail(vorbis)?.details, 'Vorbis\n44100 Hz');
    final stream = Uint8List.fromList([
      ...'fLaC'.codeUnits,
      ...word(0x80000022),
      ...Uint8List(10),
      ...word(48000 << 12),
      ...word(96000),
      ...Uint8List(16),
    ]);
    expect(mediaThumbnail(stream)?.details, '0:02\n48000 Hz');
  });
  test('Matroska reads only video dimensions and attached raster bytes, not clusters', () {
    Uint8List segment(List<int> data) =>
        Uint8List.fromList([0x1a, 0x45, 0xdf, 0xa3, 0x80, 0x18, 0x53, 0x80, 0x67, 0xff, ...data]);
    final video = segment([
      0x16,
      0x54,
      0xae,
      0x6b,
      0x8c,
      0xae,
      0x8a,
      0xe0,
      0x88,
      0xb0,
      0x82,
      5,
      0,
      0xba,
      0x82,
      2,
      208,
    ]);
    expect(mediaThumbnail(video)?.details, '1280 × 720');
    final attachment = [0x61, 0xa7, 0x80 + png.length + 3, 0x46, 0x5c, 0x80 + png.length, ...png];
    final art = segment([0x19, 0x41, 0xa4, 0x69, 0x80 + attachment.length, ...attachment]);
    expect(mediaThumbnail(art)?.artwork, png);
    expect(
      mediaThumbnail(
        art
          ..[10] = 0x1f
          ..[11] = 0x43
          ..[12] = 0xb6
          ..[13] = 0x75,
      ),
      isNull,
    );
    expect(mediaThumbnail(segment([0x80, 0])), isNull);
  });
  test('short prefixes, impossible lengths, truncated and over-budget covers never overread', () {
    for (final file in [wave(), poster(png), flac(png), id3(png)]) {
      for (var i = 0; i < file.length; i++) {
        final truncated = Uint8List.sublistView(file, 0, i);
        expect(mediaThumbnail(truncated)?.artwork, isNull);
        mediaThumbnail(Uint8List.fromList(file)..[i] = 255);
      }
    }
    expect(mediaThumbnail(poster([...png, ...Uint8List(mediaHeaderLimit)])), isNull);
  });
}
