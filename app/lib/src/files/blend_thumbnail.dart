import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show compute;

// Enough for a 512-square RGBA thumbnail plus scene headers and compression overhead.
const blendHeaderLimit = 2 << 20;

/// Reads only Blender's leading REND/TEST blocks, never scene data or linked assets.
/// A bounded file prefix is sufficient; missing or malformed previews return null.
Future<Uint8List?> blendThumbnail(Uint8List bytes) async {
  if (bytes.length < 12) return null;
  // Do not transfer a view backed by a potentially very large file to the worker.
  if (bytes.buffer.lengthInBytes > blendHeaderLimit) {
    bytes = bytes.sublist(0, bytes.length.clamp(0, blendHeaderLimit));
  }
  return bytes.length < 65536 ? _extract(bytes) : compute(_extract, bytes);
}

InputStream _open(Uint8List bytes) {
  final input = InputMemoryStream(bytes);
  final magic = ByteData.sublistView(bytes);
  if (magic.getUint32(0) == 0x28b52ffd) {
    return ZstdDecoder(maxWindowSize: 8 << 20).decodeLazy(input, verify: true);
  }
  if (magic.getUint16(0) == 0x1f8b) {
    // A single deflate block can expand far beyond the read size. Limit writes,
    // not just reads, and accept only complete TEST blocks in the decoded prefix.
    final output = OutputMemoryStream();
    try {
      const GZipDecoder().decodeStream(input, output, maxOutputSize: blendHeaderLimit, throwOnError: false);
    } on ArchiveLimitException {
      // A large scene may follow the thumbnail.
    }
    return InputMemoryStream(output.getBytes());
  }
  return input;
}

Uint8List? _extract(Uint8List bytes) {
  try {
    final input = _open(bytes);
    Uint8List take(int count) {
      if (count > blendHeaderLimit - input.position) throw const FormatException();
      final data = input.readBytes(count).toUint8List();
      if (data.length != count) throw const FormatException();
      return data;
    }

    final header = String.fromCharCodes(take(12));
    final large = header == 'BLENDER17-01';
    if (large) {
      if (!RegExp(r'^v[0-9]{4}$').hasMatch(String.fromCharCodes(take(5)))) return null;
    } else if (!RegExp(r'^BLENDER[_-][vV][0-9]{3}$').hasMatch(header)) {
      return null;
    }
    final order = header[8] == 'V' ? Endian.big : Endian.little;
    final blockSize = large
        ? 32
        : header[7] == '_'
        ? 20
        : 24;
    for (var i = 0; i < 1024; i++) {
      final block = take(blockSize);
      final fields = ByteData.sublistView(block);
      // LargeBHead8 moves len to offset 16 and widens it to 64 bits. No
      // permitted block has a nonzero high word (also avoids getUint64 on JS).
      if (large && fields.getUint32(20, order) != 0) return null;
      final length = fields.getUint32(large ? 16 : 4, order);
      if (length > blendHeaderLimit - input.position) return null;
      final code = String.fromCharCodes(block, 0, 4);
      if (code == 'REND') {
        input.skip(length);
        continue;
      }
      if (code != 'TEST' || length < 8) return null;
      final shape = ByteData.sublistView(take(8));
      final width = shape.getUint32(0, order);
      final height = shape.getUint32(4, order);
      if (width < 1 || width > 1024 || height < 1 || height > 1024 || length != 8 + width * height * 4) {
        return null;
      }
      return _png(width, height, take(length - 8));
    }
  } catch (_) {
    // Invalid compression, truncated prefix or malformed block.
  }
  return null;
}

// PNG color type 6 keeps Blender's straight RGBA, including transparent pixels.
Uint8List _png(int width, int height, Uint8List pixels) {
  final stride = width * 4;
  final rows = Uint8List((stride + 1) * height);
  for (var y = 0; y < height; y++) {
    final start = y * (stride + 1) + 1; // Filter byte 0, then a bottom-up source row.
    rows.setRange(start, start + stride, pixels, (height - y - 1) * stride);
  }
  final png = BytesBuilder(copy: false)..add([137, 80, 78, 71, 13, 10, 26, 10]);
  void word(int n) => png.add((ByteData(4)..setUint32(0, n)).buffer.asUint8List());
  void chunk(String name, Uint8List data) {
    word(data.length);
    png
      ..add(name.codeUnits)
      ..add(data);
    word(getCrc32(data, getCrc32(name.codeUnits)));
  }

  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  chunk('IHDR', header.buffer.asUint8List());
  chunk('IDAT', const ZLibEncoder().encodeBytes(rows));
  chunk('IEND', Uint8List(0));
  return png.takeBytes();
}
