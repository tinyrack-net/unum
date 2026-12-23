import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/core_client.dart';

const _image = ChatAttachment('a', 'a.png', 'image/png', 5, 20, 30);
const _text = ChatAttachment('b', 'b.txt', 'text/plain', 2, null, null);

class _Api extends CoreApi {
  _Api() : super(const CoreConfig(baseUrl: 'http://localhost'));
  final probes = <String, Completer<http.Response>>{};
  final uploads = <String>[];
  final discarded = <String>[];

  @override
  Future<ChatAttachment> uploadAttachment(String name, List<int> bytes) async {
    uploads.add(name);
    return _image;
  }

  @override
  Future<http.Response> fileRange({required String attachment, required int end}) {
    expect(end, 0);
    return (probes[attachment] = Completer<http.Response>()).future;
  }

  @override
  Future<void> discardAttachment(String id) async => discarded.add(id);
}

void main() {
  late _Api api;
  late DraftAttachments draft;
  setUp(() {
    api = _Api();
    draft = DraftAttachments(api);
  });

  test('references preserve mixed order through upload, rejection and draft restoration', () async {
    draft.addReference(_text);
    final upload = draft.add([XFile.fromData(Uint8List(5), name: _image.name)]);
    draft.addReference(const ChatAttachment('c', 'b.txt', 'text/plain', 2, null, null));
    draft.addReference(_text);
    expect(draft.ready, isFalse);
    await upload;
    expect(api.uploads, hasLength(1));
    final sent = draft.take();
    final wire = QueuedMessage('m', '', attachments: sent).toJson();
    expect(wire['attachments'], ['b', 'a', 'c']);
    expect(wire['attachment_refs'], ['b', 'c']);
    draft.putBack(sent);
    final saved = jsonDecode(jsonEncode(draft.toJson())) as List;
    draft.detach();
    final restored = DraftAttachments(api)..restore(saved);
    for (final probe in api.probes.values) {
      probe.complete(http.Response('x', 206));
    }
    await Future<void>.delayed(Duration.zero);
    final files = restored.take();
    expect(QueuedMessage('m', '', attachments: files).toJson(), wire);
    restored.putBack(files);
    restored.clear();
    restored.dispose();
    expect(api.discarded, ['a']);
  });

  test('ten-file limit counts references and uploads, not duplicate IDs or tombstones', () async {
    draft.addReference(const ChatAttachment('gone', 'x', 'text/plain', 1, null, null, 'expired'));
    await draft.add([XFile.fromData(Uint8List(5), name: _image.name)]);
    for (var i = 0; i < 9; i++) {
      draft.addReference(ChatAttachment('$i', 'same', 'text/plain', 1, null, null));
    }
    draft.addReference(_image);
    expect(draft.ready, isTrue);
    draft.addReference(_text);
    expect(draft.ready, isFalse);
    expect(draft.toJson(), hasLength(10));
    draft.dispose();
    expect(api.discarded, ['a']);
  });

  test('only uploaded metadata survives detach; validation immediately blocks send', () async {
    final upload = draft.add([XFile.fromData(Uint8List(5), name: _image.name)]);
    expect(draft.toJson(), isEmpty);
    await upload;
    final saved = jsonDecode(jsonEncode(draft.toJson())) as List;
    expect(
      saved.single.keys,
      unorderedEquals(['id', 'name', 'mime', 'size', 'width', 'height', 'expires_at']),
    );
    draft.detach();
    expect(api.discarded, isEmpty);
    final restored = DraftAttachments(api)..restore(saved);
    expect(restored.hasFiles, isTrue);
    expect(restored.ready, isFalse);
    expect(restored.take, throwsStateError);
    expect(restored.toJson(), saved);
    api.probes['a']!.complete(http.Response('x', 206));
    await Future<void>.delayed(Duration.zero);
    expect(restored.ready, isTrue);
    final sent = restored.take();
    expect(sent.single.width, 20);
    expect(sent.single.height, 30);
    restored.putBack([_text]);
    restored.putBack(sent);
    expect(restored.toJson().first, saved.single);
    expect(restored.take().map((f) => f.id), ['a', 'b']);
    restored.dispose();
    expect(api.discarded, isEmpty);
  });

  test('expired, malformed, unsafe and duplicate references never trigger extra probes', () async {
    draft.putBack([_image]);
    final valid = draft.toJson().single;
    draft.take();
    draft.restore([
      null,
      {},
      {...valid, 'expires_at': 0},
      {...valid, 'id': '../files'},
      {...valid, 'size': 'bad'},
      {...valid, 'removal': 'expired'},
      valid,
      valid,
    ]);
    expect(draft.toJson(), [valid]);
    expect(api.probes.keys, ['a']);
    api.probes['a']!.completeError(const ApiException(404, 'gone'));
    await Future<void>.delayed(Duration.zero);
    expect(draft.ready, isTrue);
    expect(draft.hasFiles, isFalse);
    draft.dispose();
    expect(api.discarded, isEmpty);
  });

  test('network failure keeps metadata but does not permit sending', () async {
    draft.putBack([_text]);
    final saved = draft.toJson();
    draft.take();
    draft.restore(saved);
    api.probes['b']!.completeError(const ApiException(503, 'offline'));
    await Future<void>.delayed(Duration.zero);
    expect(draft.ready, isFalse);
    expect(draft.toJson(), saved);
    draft.detach();
    expect(api.discarded, isEmpty);
  });

  for (final detach in [true, false]) {
    test('late validation cannot revive a draft (detach: $detach)', () async {
      draft.putBack([_text]);
      final saved = draft.toJson();
      draft.take();
      draft.restore(saved);
      if (detach) {
        draft.detach();
      } else {
        draft.dispose();
      }
      api.probes['b']!.complete(http.Response('x', 206));
      await Future<void>.delayed(Duration.zero);
      expect(draft.hasFiles, isFalse);
      expect(api.discarded, detach ? isEmpty : ['b']);
    });
  }
}
