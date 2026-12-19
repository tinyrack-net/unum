import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:unum_app/src/pages/document_commands.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  CodeLineEditingController editor(String value) {
    final c = CodeLineEditingController.fromText(value);
    addTearDown(c.dispose);
    c.selectAll();
    return c;
  }

  test('selection survives toggling, including multiline and a collapsed insertion', () {
    final c = editor('한글\nabc');
    c.surround('**');
    expect(c.selectedText, '한글\nabc');
    c.surround('**');
    expect(c.text, '한글\nabc');
    c.selection = const CodeLineSelection.collapsed(index: 1, offset: 1);
    c.surround('~~');
    expect(c.selection.extentOffset, 3);
    c.replaceSelection('z');
    expect(c.text, '한글\na~~z~~bc');
  });
  test('line commands preserve indentation, exclude trailing selection boundary and undo together', () {
    final c = editor('  a\nb\nc');
    c.selection = const CodeLineSelection(baseIndex: 2, baseOffset: 0, extentIndex: 0, extentOffset: 0);
    c.prefixLines('// ');
    expect(c.text, '  // a\n// b\nc');
    c.undo();
    expect(c.text, '  a\nb\nc');
    c.redo();
    expect(c.text, '  // a\n// b\nc');
  });
  test('indent shifts the whole line without overwriting selected words', () {
    final c = editor('let amount = 5;');
    c.selection = const CodeLineSelection(baseIndex: 0, baseOffset: 4, extentIndex: 0, extentOffset: 10);
    c.indentLines();
    expect(c.text, '  let amount = 5;');
    expect(c.selectedText, 'amount');
  });
  test('links select URL and reference paths round trip', () {
    final c = editor('선택');
    c.insertLink();
    expect(c.selectedText, 'https://');
    const path = '폴더/a (1)#.md';
    for (final from in ['', 'a/b.md']) {
      expect(resolveReference(from, documentReference(from, path)), path);
    }
    expect(resolveReference('', 'https://example.org'), isNull);
  });
}
