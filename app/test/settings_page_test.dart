import 'dart:async';

import 'package:agent_app/src/core_client.dart';
import 'package:agent_app/src/pages/policy_page.dart';
import 'package:agent_app/src/pages/settings_page.dart';
import 'package:agent_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

class _Session implements AppSession {
  @override
  final _Api api = _Api();

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  @override
  Future<LlmSettings> llmSettings() async =>
      LlmSettings.fromJson({'base_url': 'https://example.test', 'model': 'test', 'key_source': 'none'});

  final writes = <ToolPolicy>[];
  final response = Completer<ToolPolicy>();

  @override
  Future<ToolPolicy> policy() async => ToolPolicy(
    rules: {'env_*': 'ask', 'env_ex*': 'deny', 'env_write_file': 'auto', 'custom': 'deny'},
    defaultDecision: 'auto',
  );

  @override
  Future<ToolPolicy> savePolicy(ToolPolicy next) {
    writes.add(next);
    return response.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  testWidgets('model changes enable Save without moving it, reverting disables it', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ModelSettings(session: _Session())),
      ),
    );
    await tester.pumpAndSettle();
    final save = find.widgetWithText(TRButton, 'Save changes');
    final rect = tester.getRect(save);
    expect(tester.widget<TRButton>(save).onPressed, isNull);
    final url = find.byType(EditableText).first;
    await tester.enterText(url, 'https://new.example.test');
    await tester.pumpAndSettle();
    expect(tester.widget<TRButton>(save).onPressed, isNotNull);
    expect(tester.getRect(save), rect);
    await tester.enterText(url, 'https://example.test');
    await tester.pumpAndSettle();
    expect(tester.widget<TRButton>(save).onPressed, isNull);
    expect(tester.getRect(save), rect);
  });
  testWidgets('choosing a mode keeps exceptions, including existing denies', (tester) async {
    final session = _Session();
    await tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        home: Scaffold(body: PolicySettings(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Run commands').hitTestable(), findsNothing);
    await tester.tap(find.text('Smart · Recommended'));
    await tester.pump();
    final next = session.api.writes.single;
    expect(next.mode, 'smart');
    expect(next.rules['custom'], 'deny');
    session.api.response.complete(next);
    await tester.pumpAndSettle();
    expect(tester.widget<TRRadioGroup>(find.byType(TRRadioGroup)).value, 'smart');
  });
  for (final fail in [true, false]) {
    testWidgets('permissions use confirmed server rules on ${fail ? 'failure' : 'success'}', (tester) async {
      final session = _Session();
      await tester.pumpWidget(
        MaterialApp(
          theme: TinyrackTheme.light(),
          home: Scaffold(body: PolicySettings(session: session)),
        ),
      );
      await tester.pumpAndSettle();
      TRSelect<String> control(int i) => tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).at(i));
      expect(find.byType(TRRadioGroup), findsOneWidget);
      await tester.tap(find.textContaining('Advanced permissions'));
      await tester.pumpAndSettle();
      expect(control(0).value, 'inherit');
      expect(control(1).value, 'auto'); // exact rule
      expect(control(2).value, 'inherit');
      final change = control(0).onValueChange!;
      change('ask');
      change('auto');
      await tester.pump();
      expect(session.api.writes.single.rules['custom'], 'deny');
      expect(session.api.writes.single.rules['env_exec'], 'ask');
      expect(control(0).enabled, isFalse);
      expect(control(0).value, 'inherit');
      if (fail) {
        session.api.response.completeError(const ApiException(500, 'Not saved'));
      } else {
        session.api.response.complete(session.api.writes.single);
      }
      await tester.pumpAndSettle();
      expect(control(0).enabled, isTrue);
      expect(control(0).value, fail ? 'inherit' : 'ask');
      if (fail) expect(find.textContaining('Could not save permission'), findsOneWidget);
    });
  }
}
