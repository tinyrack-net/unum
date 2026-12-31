import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:unum_app/src/core_client.dart';

// From the repo root build with cargo test --offline --locked -p unum-core
// --bin unum-server --no-run. Set UNUM_MUX_TEST_BIN to the absolute test
// executable path, then run flutter test --no-pub test/connect_rust_attachment_test.dart in app/.
void main() {
  final binary = Platform.environment['UNUM_MUX_TEST_BIN'];
  test('CoreApi through authenticated Rust mux: credited upload, Range and discard', () async {
    final process = await Process.start(binary!, [
      '--ignored',
      '--exact',
      'connect::activation::tests::flutter_attachment::authenticated_mux',
      '--nocapture',
      '--format',
      'terse',
    ]);
    final stderrDone = process.stderr.transform(utf8.decoder).join();
    final decoder = ConnectStreamDecoder();
    final statuses = <int>[];
    final chunks = <int>[];
    var credits = 0;
    final frames = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .where((line) => line.startsWith('MUX:'))
        .expand((line) => decoder.feed(base64Url.decode(base64Url.normalize(line.substring(4)))))
        .map((frame) {
          if (frame.kind == ConnectStreamKind.binary) credits++;
          if (frame.kind == ConnectStreamKind.response) {
            statuses.add(jsonDecode(utf8.decode(frame.payload))['status'] as int);
          }
          return frame;
        });
    final client = ConnectReadClient(
      origin: CoreConfig.connectOrigin,
      frames: frames,
      sendFrame: (frame) async {
        if (frame.kind == ConnectStreamKind.data) chunks.add(frame.payload.length);
        process.stdin.writeln(base64Url.encode(frame.encode()).replaceAll('=', ''));
        await process.stdin.flush();
      },
    );
    addTearDown(() async {
      try {
        await process.stdin.close();
        expect(await process.exitCode.timeout(const Duration(seconds: 5)), 0, reason: await stderrDone);

        decoder.finish();
      } on TimeoutException {
        process.kill();
        rethrow;
      } finally {
        client.close();
      }
    });
    final api = CoreApi(CoreConfig.connect(client));
    const name = '한 글+&%.bin';
    final bytes = Uint8List.fromList(List.generate(65539, (i) => i % 251));
    final file = await api.uploadAttachment(name, bytes);
    expect(file.name, name);
    expect(file.size, bytes.length);
    expect(chunks, [65536, 3]);
    expect(credits, 3);
    final range = await api.fileRange(attachment: file.id, end: 65536);
    expect(range.statusCode, 206);
    expect(range.headers['content-range'], 'bytes 0-65536/65539');
    expect(range.bodyBytes, bytes.sublist(0, 65537));
    final boundary = await client.get(
      CoreConfig.connectOrigin.resolve('/api/attachments/${file.id}'),
      headers: {'Range': 'bytes=65535-65536'},
    );
    expect(boundary.statusCode, 206);
    expect(boundary.headers['content-range'], 'bytes 65535-65536/65539');
    expect(boundary.bodyBytes, bytes.sublist(65535, 65537));
    expect(await api.attachmentBytes(file.id), bytes);
    await api.discardAttachment(file.id);
    final missing = throwsA(isA<ApiException>().having((e) => e.status, 'status', 404));
    await expectLater(api.attachmentBytes(file.id), missing);
    await expectLater(api.fileRange(attachment: file.id, end: 1), missing);
    expect(statuses, [200, 206, 206, 200, 204, 404, 404]);
  }, skip: binary == null ? 'Requires the local unum-core test executable' : false);
}
