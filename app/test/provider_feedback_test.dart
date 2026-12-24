import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/llm_fields.dart';

class _Models extends Fake implements CoreApi {
  final response = Completer<List<String>>();
  int calls = 0;
  @override
  Future<List<String>> models({
    String? setupCode,
    required PutLlmProvider provider,
    required bool useServerKey,
  }) {
    calls++;
    return response.future;
  }
}

void main() {
  for (final failed in [false, true]) {
    test('setup distinguishes empty results from failed lookups (failed: $failed)', () async {
      final api = _Models();
      final draft = LlmFieldsController(
        baseUrl: 'https://example.test',
        model: 'manual',
        serverHasKey: false,
      );
      addTearDown(draft.dispose);
      final pending = draft.loadModels(api, setupCode: '');
      await draft.loadModels(api, setupCode: '');
      expect(api.calls, 1);
      expect(draft.loading, isTrue);
      if (failed) {
        api.response.completeError(const ApiException(502, 'untrusted message'));
        await expectLater(pending, throwsA(isA<ApiException>()));
      } else {
        api.response.complete([]);
        await pending;
      }
      expect(draft.error, failed ? ModelLookupIssue.failed : ModelLookupIssue.empty);
      expect(draft.loading, isFalse);
      expect(draft.manual, isTrue);
      expect(draft.model.text, 'manual');
      draft.invalidate();
      expect(draft.error, isNull);
    });
  }
}
