import 'dart:math' show min;
import 'dart:typed_data';

const _headerSize = 9;
const connectStreamMaxPayload = 65536;

enum ConnectStreamKind {
  open(1),
  data(2),
  finish(3),
  cancel(4),
  response(5),
  failure(6),
  text(7),
  binary(8);

  const ConnectStreamKind(this.tag);
  final int tag;
}

void _validate(ConnectStreamKind kind, int id, int length) {
  if (id <= 0 ||
      id > 0xffffffff ||
      length > connectStreamMaxPayload ||
      (length != 0 && (kind == ConnectStreamKind.finish || kind == ConnectStreamKind.cancel))) {
    throw const FormatException('Invalid Connect stream header');
  }
}

/// Opaque bytes after UCO1 on authenticated TLS. Never log the payload.
final class ConnectStreamFrame {
  const ConnectStreamFrame({required this.kind, required this.id, required this.payload});
  final ConnectStreamKind kind;
  final int id;
  final Uint8List payload;

  Uint8List encode() {
    _validate(kind, id, payload.length);
    final bytes = Uint8List(_headerSize + payload.length);
    ByteData.sublistView(bytes)
      ..setUint8(0, kind.tag)
      ..setUint32(1, id, Endian.big)
      ..setUint32(5, payload.length, Endian.big);
    bytes.setRange(_headerSize, bytes.length, payload);
    return bytes;
  }

  factory ConnectStreamFrame._fromHeader(Uint8List bytes) {
    final header = ByteData.sublistView(bytes);
    final tag = header.getUint8(0);
    final kind = ConnectStreamKind.values.firstWhere(
      (k) => k.tag == tag,
      orElse: () => throw const FormatException('Invalid Connect stream kind'),
    );
    final id = header.getUint32(1, Endian.big);
    final length = header.getUint32(5, Endian.big);
    _validate(kind, id, length);
    return ConnectStreamFrame(kind: kind, id: id, payload: Uint8List(length));
  }

  @override
  String toString() => 'ConnectStreamFrame($kind, ${payload.length} bytes)';
}

/// Buffers one header and at most one validated body. Errors and EOF are terminal.
final class ConnectStreamDecoder {
  final _header = Uint8List(_headerSize);
  ConnectStreamFrame? _pending;
  int _filled = 0;
  bool _closed = false;

  List<ConnectStreamFrame> feed(Uint8List input) {
    if (_closed) throw StateError('Closed Connect stream decoder');
    final frames = <ConnectStreamFrame>[];
    var offset = 0;
    while (offset < input.length) {
      if (_pending == null) {
        final count = min(input.length - offset, _headerSize - _filled);
        _header.setRange(_filled, _filled + count, input, offset);
        offset += count;
        _filled += count;
        if (_filled < _headerSize) break;
        try {
          _pending = ConnectStreamFrame._fromHeader(_header);
        } on FormatException {
          _closed = true;
          rethrow;
        }
        _filled = 0;
      }
      final frame = _pending!;
      final count = min(input.length - offset, frame.payload.length - _filled);
      frame.payload.setRange(_filled, _filled + count, input, offset);
      offset += count;
      _filled += count;
      if (_filled == frame.payload.length) {
        frames.add(frame);
        _pending = null;
        _filled = 0;
      }
    }
    return frames;
  }

  void finish() {
    if (_closed) throw StateError('Closed Connect stream decoder');
    _closed = true;
    if (_pending != null || _filled != 0) {
      _pending = null;
      throw const FormatException('Truncated Connect stream frame');
    }
  }
}
