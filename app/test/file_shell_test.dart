import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/pages/file_shell.dart';

void main() {
  const attack = '</script><script>parent.evil=true</script>한글';

  test('Android model payload stays outside the sandbox markup and travels in bounded chunks', () {
    final data = base64Encode(Uint8List(1048577)..last = 17);
    final transport = FilePayload(android: true);
    final shell = interactiveFileShell(
      '<script id="source" type="application/octet-stream">$data</script>',
      dark: true,
      native: true,
      payload: transport,
    );
    expect(shell.length, lessThan(10000));
    expect(shell, contains("postMessage('file-part')"));
    expect(shell, contains('new Uint8Array(1048577)'));
    expect(shell, isNot(contains('allow-same-origin')));
    expect(transport.pending, isTrue);
    final parts = <String>[];
    while (transport.pending) {
      final part = transport.next();
      expect(part.length, lessThanOrEqualTo(FilePayload.chunk));
      expect(part.length % 4, 0);
      parts.add(part);
    }
    expect(parts.join(), data);
  });

  test('large HTML shells use bounded WebView2 data messages', () {
    final source = '한글' * 360000;
    final payload = FilePayload();
    final shell = staticFileShell(source, dark: false, payload: payload);
    expect(shell.length, lessThan(10000));
    expect(shell, isNot(contains('allow-scripts')));
    final parts = <String>[];
    while (payload.pending) {
      final part = payload.next();
      expect(part.length, lessThanOrEqualTo(FilePayload.chunk));
      parts.add(part);
    }
    expect(utf8.decode(base64Decode(parts.join())), source);
  });
  test('interactive preview isolates file bytes without a capsule bridge', () {
    for (final native in [true, false]) {
      final shell = interactiveFileShell(attack, dark: false, native: native);
      expect(shell, contains("frame.setAttribute('sandbox', 'allow-scripts')"));
      expect(shell, isNot(contains('allow-same-origin')));
      expect(shell, isNot(contains('unumMountCapsule')));
      expect(shell, isNot(contains('parent.evil')));
      final payload = RegExp(r"mount\('([^']+)'\)").firstMatch(shell)![1]!;
      final child = utf8.decode(base64Decode(payload));
      expect(child, contains("connect-src 'none'"));
      expect(child, endsWith(attack));
    }
  });
  test('static preview shell keeps files opaque and never serves API requests', () {
    final shell = staticFileShell(attack, dark: true);
    expect(shell, contains("frame.setAttribute('sandbox', '')"));
    expect(shell, isNot(contains('parent.evil')));
    expect(shell, isNot(contains('unumMountCapsule')));
    expect(shell, isNot(contains('allow-scripts')));
  });
}
