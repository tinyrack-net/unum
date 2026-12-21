import 'dart:math' as math;
import 'dart:typed_data';

/// No players, paths, URLs or arbitrary tag text. Only a still raster, actual
/// PCM amplitudes and numeric metadata can leave the bounded header reader.
class MediaThumbnail {
  MediaThumbnail({this.artwork, this.peaks, this.details});
  final Uint8List? artwork;
  final List<double>? peaks;
  final String? details;
}

/// Match the server's waveform candidates, including older binary uploads.
/// The server still validates the container and decodes actual audio samples.
bool supportsAudioWaveform(String name, String? mime) {
  if (mime != null && mime.isNotEmpty && mime != 'application/octet-stream') {
    return const {'audio/mpeg', 'audio/flac', 'audio/aac', 'audio/mp4'}.contains(mime);
  }
  final dot = name.lastIndexOf('.');
  return dot >= 0 && const {'mp3', 'flac', 'aac', 'm4a'}.contains(name.substring(dot + 1).toLowerCase());
}

const mediaHeaderLimit = 512 * 1024;

bool isStillRaster(Uint8List bytes) =>
    _matches(bytes, 0, '\x89PNG\r\n\x1a\n') || _matches(bytes, 0, '\xff\xd8\xff');

bool _matches(Uint8List bytes, int offset, String value) {
  if (offset + value.length > bytes.length) return false;
  for (var i = 0; i < value.length; i++) {
    if (bytes[offset + i] != value.codeUnitAt(i)) return false;
  }
  return true;
}

bool needsMediaHeader(Uint8List data) =>
    _matches(data, 0, 'RIFF') ||
    _matches(data, 0, 'ID3') ||
    _matches(data, 0, 'fLaC') ||
    _matches(data, 0, '\x1a\x45\xdf\xa3') ||
    _matches(data, 4, 'ftyp');

MediaThumbnail? mediaThumbnail(Uint8List bytes) {
  final data = Uint8List.sublistView(bytes, 0, math.min(bytes.length, mediaHeaderLimit));
  if (_matches(data, 0, 'RIFF') && _matches(data, 8, 'WAVE')) return _wave(data);
  if (_matches(data, 0, 'ID3')) return _id3(data);
  if (_matches(data, 0, 'fLaC')) return _flac(data);
  if (_matches(data, 4, 'ftyp')) return _movie(data);
  if (_matches(data, 0, '\x1a\x45\xdf\xa3')) return _matroska(data);
  if (_matches(data, 0, 'OggS') && data.length >= 28 && data[4] == 0 && data[5] == 2 && data[26] > 0) {
    final packet = 27 + data[26];
    if (packet + data[27] > data.length) return null;
    if (data[27] >= 19 && _matches(data, packet, 'OpusHead') && data[packet + 9] > 0) {
      return MediaThumbnail(details: 'Opus\n48 kHz');
    }
    if (data[27] >= 30 && _matches(data, packet, '\x01vorbis')) {
      final rate = ByteData.sublistView(data).getUint32(packet + 12, Endian.little);
      if (rate > 0) return MediaThumbnail(details: 'Vorbis\n$rate Hz');
    }
  }
  return _mp3(data, 0);
}

String _time(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

MediaThumbnail? _wave(Uint8List bytes) {
  final b = ByteData.sublistView(bytes);
  int u16(int p) => b.getUint16(p, Endian.little);
  int u32(int p) => b.getUint32(p, Endian.little);
  final end = 8 + u32(4);
  var channels = 0, rate = 0, stride = 0, bits = 0;
  var p = 12;
  for (var i = 0; i < 128 && p + 8 <= math.min(end, bytes.length); i++) {
    final size = u32(p + 4);
    final start = p + 8;
    if (start + size > end) return null;
    if (_matches(bytes, p, 'fmt ')) {
      if (size < 16 || start + 16 > bytes.length || u16(start) != 1) return null;
      channels = u16(start + 2);
      rate = u32(start + 4);
      stride = u16(start + 12);
      bits = u16(start + 14);
      if (channels < 1 ||
          channels > 8 ||
          rate == 0 ||
          !const {8, 16, 24, 32}.contains(bits) ||
          stride != channels * (bits ~/ 8)) {
        return null;
      }
    } else if (_matches(bytes, p, 'data') && stride != 0) {
      final frames = math.min(size, bytes.length - start) ~/ stride;
      if (frames == 0) return null;
      final peaks = List<double>.filled(math.min(80, frames), 0);
      // Bound work on the UI isolate even for long mono samples.
      final step = math.max(1, frames * channels ~/ 32768);
      for (var frame = 0; frame < frames; frame += step) {
        final bin = frame * peaks.length ~/ frames;
        for (var c = 0; c < channels; c++) {
          final offset = start + frame * stride + c * (bits ~/ 8);
          // For 24/32-bit PCM, the most significant 16 bits suffice.
          final amplitude = bits == 8
              ? (bytes[offset] - 128) / 128
              : b.getInt16(offset + bits ~/ 8 - 2, Endian.little) / 32768;
          peaks[bin] = math.max(peaks[bin], amplitude.abs());
        }
      }
      return MediaThumbnail(peaks: peaks, details: '${_time(size ~/ stride ~/ rate)} · $rate Hz');
    }
    p = start + size + (size & 1);
  }
  return null;
}

MediaThumbnail? _mp3(Uint8List bytes, int p) {
  if (p + 4 > bytes.length || bytes[p] != 255 || bytes[p + 1] & 0xe6 != 0xe2) return null;
  final version = (bytes[p + 1] >> 3) & 3;
  final index = (bytes[p + 2] >> 2) & 3;
  if (version == 1 || index == 3 || bytes[p + 2] >> 4 == 15) return null;
  final rate =
      const [44100, 48000, 32000][index] >>
      (version == 3
          ? 0
          : version == 2
          ? 1
          : 2);
  return MediaThumbnail(details: 'MP3\n$rate Hz');
}

MediaThumbnail? _id3(Uint8List bytes) {
  if (bytes.length < 10 || (bytes[3] != 3 && bytes[3] != 4) || bytes[5] != 0) return null;
  int syncSafe(int offset) {
    var result = 0;
    for (var i = offset; i < offset + 4; i++) {
      if (bytes[i] >= 128) return -1;
      result = result * 128 + bytes[i];
    }
    return result;
  }

  final end = 10 + syncSafe(6);
  if (end < 10) return null;
  final b = ByteData.sublistView(bytes);
  var p = 10;
  for (var i = 0; i < 128 && p + 10 <= math.min(end, bytes.length); i++) {
    final size = bytes[3] == 4 ? syncSafe(p + 4) : b.getUint32(p + 4);
    final next = p + 10 + size;
    if (size <= 0 || next > end || next > bytes.length) break;
    if (_matches(bytes, p, 'APIC') && bytes[p + 9] == 0 && size >= 5) {
      final encoding = bytes[p + 10];
      var pos = p + 11;
      while (pos < next && bytes[pos] != 0) {
        pos++;
      }
      if (pos + 2 >= next || encoding > 3 || _matches(bytes, p + 11, '-->')) break;
      pos += 2; // MIME terminator and picture type
      final width = encoding == 1 || encoding == 2 ? 2 : 1;
      for (; pos + width <= next; pos += width) {
        if (bytes[pos] == 0 && bytes[pos + width - 1] == 0) {
          final art = Uint8List.sublistView(bytes, pos + width, next);
          if (isStillRaster(art)) return MediaThumbnail(artwork: art);
          break;
        }
      }
    }
    p = next;
  }
  return _mp3(bytes, end);
}

MediaThumbnail? _flac(Uint8List bytes) {
  final b = ByteData.sublistView(bytes);
  String? details;
  var p = 4;
  for (var i = 0; i < 128 && p + 4 <= bytes.length; i++) {
    final type = bytes[p] & 127;
    final length = b.getUint32(p) & 0xffffff;
    final start = p + 4, end = start + length;
    if (end > bytes.length) break;
    if (type == 0 && length == 34) {
      final rate = b.getUint32(start + 10) >>> 12;
      final samples = (bytes[start + 13] & 15) * 0x100000000 + b.getUint32(start + 14);
      if (rate > 0) details = samples == 0 ? 'FLAC\n$rate Hz' : '${_time(samples ~/ rate)}\n$rate Hz';
    } else if (type == 6 && length >= 32) {
      final description = start + 8 + b.getUint32(start + 4);
      if (description + 4 > end || _matches(bytes, start + 8, '-->')) break;
      final size = description + 20 + b.getUint32(description);
      if (size + 4 > end || size + 4 + b.getUint32(size) != end) break;
      final art = Uint8List.sublistView(bytes, size + 4, end);
      if (isStillRaster(art)) return MediaThumbnail(artwork: art, details: details);
    }
    if (bytes[p] & 128 != 0) break;
    p = end;
  }
  return details == null ? null : MediaThumbnail(details: details);
}

// Walk only known ISO BMFF metadata paths. Never scan mdat for image-like
// sequences, follow data references or hand media bytes to a player.
MediaThumbnail? _movie(Uint8List bytes) {
  final b = ByteData.sublistView(bytes);
  Uint8List? artwork;
  String? time, resolution;
  var budget = 256;
  void boxes(int p, int end, String parent) {
    while (budget-- > 0 && p + 8 <= math.min(end, bytes.length)) {
      final size = b.getUint32(p);
      final next = p + size;
      if (size < 8 || next > end) return;
      final type = String.fromCharCodes(bytes, p + 4, p + 8);
      final start = p + 8;
      final available = math.min(next, bytes.length) - start;
      switch ('$parent/$type') {
        case '/moov':
        case 'moov/trak':
        case 'moov/udta':
        case 'meta/ilst':
        case 'ilst/covr':
          boxes(start, next, type);
        case 'udta/meta':
        case 'moov/meta':
          boxes(start + 4, next, type);
        case 'covr/data':
          if (available > 8 && next <= bytes.length && const {13, 14}.contains(b.getUint32(start))) {
            final art = Uint8List.sublistView(bytes, start + 8, next);
            if (isStillRaster(art)) artwork = art;
          }
        case 'moov/mvhd':
          if (available >= 20 && bytes[start] == 0) {
            final scale = b.getUint32(start + 12), ticks = b.getUint32(start + 16);
            if (scale > 0 && ticks > 0 && ticks != 0xffffffff) time = _time(ticks ~/ scale);
          }
        case 'trak/tkhd':
          if (available >= 84 && bytes[start] == 0) {
            final w = b.getUint16(start + 76), h = b.getUint16(start + 80);
            if (w > 0 && h > 0) resolution ??= '$w × $h';
          }
      }
      p = next;
    }
  }

  boxes(0, 0xffffffff, '');
  return _videoInfo(artwork, resolution, time);
}

MediaThumbnail? _videoInfo(Uint8List? artwork, String? resolution, String? time) {
  final details = [resolution, time].nonNulls.join('\n');
  if (artwork == null && details.isEmpty) return null;
  return MediaThumbnail(artwork: artwork, details: details.isEmpty ? null : details);
}

// EBML IDs retain their length marker; sizes do not. Only descend through
// Segment → Tracks → TrackEntry → Video or Attachments → AttachedFile.
// An unknown-length Segment is common for streams; cap it at our prefix.
MediaThumbnail? _matroska(Uint8List bytes) {
  var budget = 256;
  String? resolution;
  Uint8List? artwork;
  void elements(int p, int end, int parent) {
    var width = 0, height = 0;
    while (budget-- > 0 && p < end) {
      final idLength = 9 - bytes[p].bitLength;
      if (idLength > 4 || p + idLength >= end) return;
      var id = 0;
      for (var i = 0; i < idLength; i++) {
        id = id * 256 + bytes[p++];
      }
      final sizeLength = 9 - bytes[p].bitLength;
      if (sizeLength > 8 || p + sizeLength > end) return;
      var size = bytes[p++] & (0xff >> sizeLength);
      for (var i = 1; i < sizeLength; i++) {
        size = math.min(mediaHeaderLimit + 1, size * 256 + bytes[p++]);
      }
      final next = p + size;
      switch ((parent, id)) {
        case (0, 0x18538067): // Segment
        case (0x18538067, 0x1654ae6b): // Tracks
        case (0x1654ae6b, 0xae): // TrackEntry
        case (0xae, 0xe0): // Video
        case (0x18538067, 0x1941a469): // Attachments
        case (0x1941a469, 0x61a7): // AttachedFile
          elements(p, math.min(end, next), id);
        case (0xe0, 0xb0 || 0xba): // PixelWidth, PixelHeight
          if (next > end || size < 1 || size > 4) return;
          var value = 0;
          for (var i = p; i < next; i++) {
            value = value * 256 + bytes[i];
          }
          if (id == 0xb0) {
            width = value;
          } else {
            height = value;
          }
          if (width > 0 && height > 0) resolution ??= '$width × $height';
        case (0x61a7, 0x465c): // FileData, not the filename or description
          if (next > end) return;
          final art = Uint8List.sublistView(bytes, p, next);
          if (isStillRaster(art)) artwork ??= art;
      }
      p = next;
    }
  }

  elements(0, bytes.length, 0);
  return _videoInfo(artwork, resolution, null);
}
