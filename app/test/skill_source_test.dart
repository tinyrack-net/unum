import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/skill_source.dart';
import 'package:yaml/yaml.dart';

void main() {
  const source = SkillSource(
    name: 'true',
    description: '書類: "안내"\n# café 🤗',
    metadata: '# notes\ncustom:\n  list: [a, true, 3]\n  title: |-\n    안녕\n    世界\n',
    body: '\n## hello\n---\n',
  );
  test('round trips quoted fields and retains metadata source', () {
    final result = SkillSource.parse(source.encode());
    expect(result.name, source.name);
    expect(result.description, source.description);
    expect(result.metadata, source.metadata);
    expect(result.body, source.body);
  });
  test('BOM, CRLF, mixed field order, block scalars and one separator', () {
    final result = SkillSource.parse(
      '\ufeff---  \r\nlicense: MIT\r\ndescription: |-\r\n  ひ\r\n  둘\r\nname: pdf\r\nextra: true\r\n---\r\n\r\n\r\nA\r\n',
    );
    expect(result.description, 'ひ\n둘');
    expect(result.metadata, 'license: MIT\r\nextra: true\r\n');
    expect(result.body, '\r\nA\r\n');
  });
  test('flow metadata and server empty mapping remain maps', () {
    for (final meta in ['{}\n', '{foo: [a, b], bar: {x: 2}}']) {
      final s = SkillSource(name: 'pdf', description: 'd', metadata: meta, body: '');
      expect(loadYaml(SkillSource.parse(s.encode()).metadata), loadYaml(meta));
    }
    expect(SkillSource.parse('---\nname: a\ndescription: d\n---').metadata, '');
  });
  test('rejects malformed, ambiguous, executable or invalid fields', () {
    for (final front in [
      'name: abc',
      'name: true\ndescription: text',
      'name: a\ndescription: []',
      'name: -bad\ndescription: x',
      'name: abc\ndescription: x\nname: twice',
      'name: a\ndescription: x\nextra: !unsafe stuff',
      'name: &s abc\ndescription: *s',
      'name: abc\ndescription: test\nother: [',
    ]) {
      expect(() => SkillSource.parse('---\n$front\n---\n'), throwsFormatException, reason: front);
    }
    expect(() => SkillSource.parse('---\nname: x\ndescription: d'), throwsFormatException);
    expect(
      () => const SkillSource(name: 'x', description: 'd', metadata: 'name: y', body: '').encode(),
      throwsFormatException,
    );
  });
  testWidgets('invalid text stays editable, back protects changes, apply returns a draft', (tester) async {
    SkillSource? result;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TRButton(
              onPressed: () async {
                result = await editSkillSource(context, source);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final editor = find.byType(EditableText);
    await tester.enterText(editor, 'invalid\n' * 80);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.enterText(editor, 'invalid');
    await tester.pump();
    await tester.tap(find.text('Apply to draft'));
    await tester.pumpAndSettle();
    expect(find.text(tester.widget<TRTextField>(find.byType(TRTextField)).errorText!), findsOneWidget);
    expect(tester.widget<EditableText>(editor).controller.text, 'invalid');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.enterText(editor, '${source.encode()}new');
    await tester.pump();
    await tester.tap(find.text('Apply to draft'));
    await tester.pumpAndSettle();
    expect(result?.body, '${source.body}new');
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(editor, 'changed');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(result, isNull);
  });
}
