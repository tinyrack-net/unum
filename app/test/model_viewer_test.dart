import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show MethodChannel, rootBundle;
import 'package:http/http.dart' as http;
import 'package:archive/archive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/model_viewer.dart';
import 'package:unum_app/src/files/preview.dart';
import 'package:unum_app/src/files/renderers.dart';
import 'package:unum_app/src/files/source.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('blend signature and original are retained, oversized snapshots are not read', () async {
    final bytes = utf8.encode('BLENDER-v405');
    final preview = await loadPreview(FileSource.memory('Scene.BLEND', bytes));
    expect(preview.kind, FileKind.model);
    expect(preview.original, bytes);
    expect(identify(Uint8List(16), 'blend'), FileKind.unknown);
    expect(identify(utf8.encode('BLENDER17-01v0500'), 'blend'), FileKind.model);
    final huge = FileSource(
      'huge.blend',
      () async => fail('full read'),
      size: 33 << 20,
      prefix: (end) async => http.Response.bytes(Uint8List(end + 1)..setAll(0, bytes), 206),
    );
    expect((await loadPreview(huge)).unavailable, PreviewUnavailable.tooLarge);
  });

  test('compressed Blender scene may expand beyond the previous 64 MiB limit', () async {
    final block = Uint8List(1024 * 1024);
    final chunk = ZstdEncoder().encodeBytes(block);
    final compressed = BytesBuilder(copy: false)
      ..add(ZstdEncoder().encodeBytes(utf8.encode('BLENDER17-01v0503')));
    for (var i = 0; i < 64; i++) {
      compressed.add(chunk);
    }
    final preview = await loadPreview(FileSource.memory('packed.blend', compressed.takeBytes()));
    final document = await modelDocument(preview, null, 'error');
    expect(document.length, greaterThan((64 << 20) * 4 ~/ 3));
    expect(document, contains('data-format="blend"'));
  });

  test('a scene declaring more than 256 MiB cannot reach the importer', () async {
    // Zstandard single-segment frame with a 4-byte size and an empty final block.
    final bytes = Uint8List.fromList([0x28, 0xb5, 0x2f, 0xfd, 0xa0, 1, 0, 0, 0x10, 1, 0, 0]);
    final preview = await loadPreview(FileSource.memory('oversized.blend', bytes));
    await expectLater(modelDocument(preview, null, 'error'), throwsA(isA<ArchiveLimitException>()));
  });

  test('model dispatch, signatures and binary STL range probes', () {
    for (final entry in {
      'glb': 'glTF\x02\x00\x00\x00',
      'gltf': '  {"asset":',
      'obj': 'v 0 0 0',
      'ply': 'ply\nformat ascii',
      'stl': 'solid mesh',
      'fbx': 'Kaydara FBX Binary',
    }.entries) {
      expect(identify(utf8.encode(entry.value), entry.key), FileKind.model);
    }
    final stl = Uint8List(512);
    ByteData.sublistView(stl).setUint32(80, 150000, Endian.little);
    expect(identify(stl, 'stl', length: 7500084), FileKind.model);
    expect(identify(stl, 'stl', length: 7500083), FileKind.unknown);
    expect(identify(utf8.encode('%PDF-1.4'), 'obj'), FileKind.pdf);
  });

  test('the packaged viewer receives base64 data, never attachment markup or paths', () async {
    const attack = '</script><script>NOT_FROM_THE_BUNDLE()</script>';
    final bytes = utf8.encode('BLENDER-v405$attack');
    for (final data in [bytes, GZipEncoder().encodeBytes(bytes), ZstdEncoder().encodeBytes(bytes)]) {
      final preview = await loadPreview(FileSource.memory('$attack.blend', data));
      final html = await modelDocument(preview, null, '<error>');
      expect(html, contains(base64Encode(bytes)));
      expect(html, isNot(contains('NOT_FROM_THE_BUNDLE')));
      expect(html, contains('&lt;error&gt;'));
      expect(html, isNot(contains('unsafe-eval')));
      expect(preview.original, data);
    }
  });

  testWidgets('a Blender poster remains visible when the renderer cannot load', (t) async {
    // Windows assumes WebView support without querying the desktop channel.
    // Fail the renderer asset even if modelDocument cached it in an earlier test.
    const script = 'assets/model/viewer.js';
    rootBundle.evict(script);
    final messenger = t.binding.defaultBinaryMessenger;
    // Resolve the Linux capability probe inside the test clock and exercise
    // the same missing renderer path as on Windows.
    const desktop = MethodChannel('net.tinyrack.unum/capsule-desktop');
    messenger.setMockMethodCallHandler(desktop, (call) async {
      expect(call.method, 'supported');
      return true;
    });
    messenger.setMockMessageHandler('flutter/assets', (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(desktop, null);
      messenger.setMockMessageHandler('flutter/assets', null);
      rootBundle.evict(script);
    });
    final bytes = Uint8List(48)..setAll(0, 'BLENDER-v405TEST'.codeUnits);
    ByteData.sublistView(bytes)
      ..setUint32(16, 12, Endian.little)
      ..setUint32(36, 1, Endian.little)
      ..setUint32(40, 1, Endian.little)
      ..setUint32(44, 0x80abcdef);
    final preview = await loadPreview(FileSource.memory('cube.blend', bytes));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: PreviewBody(preview: preview)),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(find.textContaining('3D preview unavailable'), findsOneWidget);
  });
}
