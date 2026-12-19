import 'dart:async';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/chat/attachments.dart';

class _Api extends CoreApi {
  _Api() : super(const CoreConfig(baseUrl: 'http://localhost'));
  final started = Completer<void>();
  final upload = Completer<ChatAttachment>();
  final discarded = <String>[];
  @override
  Future<ChatAttachment> uploadAttachment(String name, List<int> bytes) {
    started.complete();
    return upload.future;
  }

  @override
  Future<void> discardAttachment(String id) async {
    discarded.add(id);
  }
}

void main() {
  const file = ChatAttachment('id', 'hello.txt', 'text/plain', 1, null, null);
  for (final clear in [false, true]) {
    test('upload finishing after draft change: $clear', () async {
      final api = _Api();
      final draft = DraftAttachments(api);
      final pending = draft.add([
        XFile.fromData(Uint8List.fromList([65]), name: file.name),
      ]);
      await api.started.future;
      expect(draft.ready, isFalse);
      if (clear) draft.clear();
      api.upload.complete(file);
      await pending;
      expect(draft.ready, isTrue);
      expect(draft.take(), clear ? isEmpty : [file]);
      draft.dispose();
      expect(api.discarded, clear ? ['id'] : isEmpty);
    });
  }
}
