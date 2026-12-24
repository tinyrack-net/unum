import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/files/blend_thumbnail.dart';

Uint8List _blend(String header, {int width = 1, int length = 16, String code = 'TEST'}) {
  final order = header[8] == 'V' ? Endian.big : Endian.little;
  final large = header.length == 17;
  Uint8List block(String tag, int size) {
    final data = Uint8List(
      large
          ? 32
          : header[7] == '_'
          ? 20
          : 24,
    )..setAll(0, tag.codeUnits);
    ByteData.sublistView(data).setUint32(large ? 16 : 4, size, order);
    return data;
  }

  final shape = ByteData(8)
    ..setUint32(0, width, order)
    ..setUint32(4, 2, order);
  return Uint8List.fromList([
    ...header.codeUnits,
    ...block('REND', 4),
    ...'TEST'.codeUnits,
    ...block(code, length),
    ...shape.buffer.asUint8List(),
    0,
    0,
    255,
    255,
    255,
    0,
    0,
    255,
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final header in ['BLENDER_v280', 'BLENDER-V300', 'BLENDER-v405', 'BLENDER17-01v0500']) {
    test('$header returns a top-down RGBA PNG after REND', () async {
      final png = await blendThumbnail(_blend(header));
      expect(png!.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      final codec = await ui.instantiateImageCodec(png);
      addTearDown(codec.dispose);
      final image = (await codec.getNextFrame()).image;
      addTearDown(image.dispose);
      expect([image.width, image.height], [1, 2]);
      final rgba = await image.toByteData();
      expect(rgba!.buffer.asUint8List(), [255, 0, 0, 255, 0, 0, 255, 255]);
    });
  }
  test('gzip and concatenated Zstandard frames match the original', () async {
    final raw = _blend('BLENDER17-01v0501');
    final png = await blendThumbnail(raw);
    final gzip = GZipEncoder().encodeBytes(raw);
    final zstd = ZstdEncoder();
    final frames = Uint8List.fromList([
      ...zstd.encodeBytes(raw.sublist(0, 17)),
      ...zstd.encodeBytes(raw.sublist(17)),
    ]);
    expect(await blendThumbnail(gzip), png);
    expect(await blendThumbnail(frames), png);
    expect(await blendThumbnail(frames.sublist(0, frames.length - 5)), isNull);
  });
  test('rejects malformed, oversized, truncated and unrelated data', () async {
    const header = 'BLENDER17-01v0500';
    final valid = _blend(header);
    for (final data in [
      Uint8List(0),
      _blend('BLENDER17-02v0500'),
      _blend('BLENDER-x300'),
      _blend(header, width: 0),
      _blend(header, width: 0xffffffff),
      _blend(header, length: 15),
      _blend(header, code: 'ENDB'),
      _blend(header)..[17 + 20] = 1,
      valid.sublist(0, valid.length - 1),
      Uint8List.fromList([0x1f, 0x8b, ...valid]),
    ]) {
      expect(await blendThumbnail(data), isNull);
    }
  });
}
