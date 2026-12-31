import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/stream_wire.dart';

// Same synthetic bytes as crates/proto/src/connect/stream.rs.
final _golden = Uint8List.fromList([
  1,
  1,
  2,
  3,
  4,
  0,
  0,
  0,
  2,
  0,
  255,
  2,
  255,
  255,
  255,
  255,
  0,
  0,
  0,
  1,
  128,
  3,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  0,
  4,
  0,
  0,
  0,
  2,
  0,
  0,
  0,
  0,
  5,
  0,
  0,
  0,
  3,
  0,
  0,
  0,
  0,
  6,
  0,
  0,
  0,
  4,
  0,
  0,
  0,
  1,
  42,
  7,
  0,
  0,
  0,
  5,
  0,
  0,
  0,
  1,
  254,
  8,
  0,
  0,
  0,
  6,
  0,
  0,
  0,
  2,
  171,
  205,
]);

ConnectStreamFrame _frame(ConnectStreamKind kind, int id, List<int> payload) =>
    ConnectStreamFrame(kind: kind, id: id, payload: Uint8List.fromList(payload));

void main() {
  test('all kinds match Rust bytes at every split', () {
    final expected = [
      _frame(ConnectStreamKind.open, 0x01020304, [0, 255]),
      _frame(ConnectStreamKind.data, 0xffffffff, [128]),
      _frame(ConnectStreamKind.finish, 1, []),
      _frame(ConnectStreamKind.cancel, 2, []),
      _frame(ConnectStreamKind.response, 3, []),
      _frame(ConnectStreamKind.failure, 4, [42]),
      _frame(ConnectStreamKind.text, 5, [254]),
      _frame(ConnectStreamKind.binary, 6, [171, 205]),
    ];
    expect(expected.expand((f) => f.encode()), orderedEquals(_golden));
    expect(expected.last.toString(), isNot(contains('171')));
    for (var i = 0; i <= _golden.length; i++) {
      final d = ConnectStreamDecoder();
      final frames = [...d.feed(_golden.sublist(0, i)), ...d.feed(_golden.sublist(i))];
      d.finish();
      expect(frames.length, expected.length);
      for (var j = 0; j < frames.length; j++) {
        expect(frames[j].kind, expected[j].kind);
        expect(frames[j].id, expected[j].id);
        expect(frames[j].payload, expected[j].payload);
      }
    }
  });

  test('bad headers and partial EOF are terminal', () {
    for (final header in [
      [0, 0, 0, 0, 1, 0, 0, 0, 0],
      [9, 0, 0, 0, 1, 0, 0, 0, 0],
      [1, 0, 0, 0, 0, 0, 0, 0, 0],
      [2, 0, 0, 0, 1, 0, 1, 0, 1],
      [3, 0, 0, 0, 1, 0, 0, 0, 1],
      [4, 0, 0, 0, 1, 0, 0, 0, 1],
    ]) {
      final d = ConnectStreamDecoder();
      expect(() => d.feed(Uint8List.fromList(header)), throwsFormatException);
      expect(() => d.feed(_golden), throwsStateError);
      expect(d.finish, throwsStateError);
    }
    for (var i = 1; i < 11; i++) {
      final d = ConnectStreamDecoder();
      expect(d.feed(_golden.sublist(0, i)), isEmpty);
      expect(d.finish, throwsFormatException);
      expect(() => d.feed(_golden), throwsStateError);
    }
  });

  test('limits and single-byte reads', () {
    final frame = _frame(ConnectStreamKind.data, 1, List.filled(65536, 42));
    final bytes = frame.encode();
    expect(bytes.sublist(5, 9), [0, 1, 0, 0]);
    final d = ConnectStreamDecoder();
    final frames = bytes.expand((b) => d.feed(Uint8List.fromList([b]))).toList();
    d.finish();
    expect(frames.single.payload, frame.payload);
    for (final invalid in [
      _frame(ConnectStreamKind.data, 1, Uint8List(65537)),
      _frame(ConnectStreamKind.finish, 1, [1]),
      _frame(ConnectStreamKind.cancel, 1, [1]),
      for (final id in [-1, 0, 0x100000000]) _frame(ConnectStreamKind.open, id, []),
    ]) {
      expect(invalid.encode, throwsFormatException);
    }
  });
}
