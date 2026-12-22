import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

const _spacingOwners = {
  'lib/src/chat/chat_layout.dart',
  'lib/src/files/file_layout.dart',
  'lib/src/shell_layout.dart',
  'lib/src/product_layout.dart',
};

const _symbols = [
  'TRSpacing',
  'TRLayoutGap',
  'TRTextVariant',
  'TRTextColor',
  'AppText',
  'TRAppearance',
  'TRIntent',
  'AppAction',
  'Row',
  'Column',
  'Wrap',
  'Padding',
  'LayoutBuilder',
  'TRFlowColumn',
  'TRActionGroup',
];

class _Audit {
  final counts = {for (final name in _symbols) name: 0};
  final issues = <String>[];

  void check(String path, String source) {
    final parsed = parseString(content: source, path: path);
    final visitor = _LayoutVisitor(counts, path, (offset, message) {
      final pos = parsed.lineInfo.getLocation(offset);
      issues.add('$path:${pos.lineNumber}:${pos.columnNumber} $message');
    });
    // Import/export combinators describe visibility, not uses.
    for (final declaration in parsed.unit.declarations) {
      declaration.accept(visitor);
    }
  }

  void scan(Directory lib) {
    final files =
        lib
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty, reason: lib.path);
    for (final file in files) {
      final relative = file.path
          .substring(lib.path.length)
          .split(Platform.pathSeparator)
          .where((part) => part.isNotEmpty)
          .join('/');
      check('lib/$relative', file.readAsStringSync());
    }
  }
}

class _LayoutVisitor extends RecursiveAstVisitor<void> {
  _LayoutVisitor(this.counts, this.path, this.report);
  final Map<String, int> counts;
  final String path;
  final void Function(int, String) report;

  // Count syntactic references, not just constructor calls. A prefixed access
  // contains an identifier; explicit constructors and typedefs use NamedType.
  void _reference(String name, int offset) {
    if (path != 'lib/src/text_roles.dart' &&
        (name == 'TRTextColor' ||
            (name == 'TRTextVariant' &&
                !const {'lib/src/chat/chat_markdown.dart', 'lib/src/files/renderers.dart'}.contains(path)))) {
      report(offset, 'Choose a copy role from AppText instead of $name.');
    }
    if (path != 'lib/src/action_roles.dart' && (name == 'TRAppearance' || name == 'TRIntent')) {
      report(offset, 'Use the command role from AppAction instead of $name.');
    }
    final count = counts[name];
    if (count != null) counts[name] = count + 1;
    if (name == 'TRGeneratedSpacing' || (name == 'TRSpacing' && !_spacingOwners.contains(path))) {
      report(offset, 'Use semantic layout tokens instead of $name.');
    }
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    _reference(node.name, node.offset);
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitNamedType(NamedType node) {
    _reference(node.name.lexeme, node.name.offset);
    super.visitNamedType(node);
  }

  @override
  void visitComment(Comment node) {} // Includes documentation references.

  @override
  void visitDotShorthandPropertyAccess(DotShorthandPropertyAccess node) {
    final arg = node.thisOrAncestorOfType<NamedArgument>();
    final owner = switch (arg?.name.lexeme) {
      'appearance' => 'TRAppearance',
      'intent' => 'TRIntent',
      'color' || 'variant'
          when arg?.parent?.parent?.toSource().split('(').first.split('.').contains('TRText') == true =>
        arg!.name.lexeme == 'color' ? 'TRTextColor' : 'TRTextVariant',
      _ => null,
    };
    if (owner != null) _reference(owner, node.offset);
    super.visitDotShorthandPropertyAccess(node);
  }

  @override
  void visitNamedArgument(NamedArgument node) {
    final name = node.name.lexeme;
    if (name == 'spacing' || name == 'runSpacing') {
      var value = node.argumentExpression.unParenthesized;
      while (value is PrefixExpression && value.operator.lexeme == '-') {
        value = value.operand.unParenthesized;
      }
      if ((value is IntegerLiteral && value.value != 0) || (value is DoubleLiteral && value.value != 0)) {
        report(node.offset, 'Use a semantic gap or zero for $name.');
      }
    }
    super.visitNamedArgument(node);
  }
}

void main() {
  test('shorthand is checked at the command and text slots only', () {
    final audit = _Audit()
      ..check('lib/example.dart', """
      build() => [ui.TRButton(appearance: .ghost, intent: ok ? .primary : .neutral),
        TRText('a',variant:.label), const ui.TRText.inherit('b',color:.muted),
        TRBadge(variant:.info), TRText('ok', align:.center)];
    """);
    expect(audit.issues, hasLength(5));
  });
  test('command appearance and intent belong to the action policy', () {
    final audit = _Audit()
      ..check(
        'lib/src/pages/page.dart',
        'build() => [AppAction.commit,ui.TRAppearance.ghost,TRIntent.primary];',
      )
      ..check('lib/src/action_roles.dart', 'build() => [TRAppearance.ghost,TRIntent.danger];');
    expect(audit.issues, hasLength(2));
    expect(audit.issues.first, contains('TRAppearance'));
    expect(audit.issues.last, contains('TRIntent'));
  });
  test('only content parsers may select document typography', () {
    final audit = _Audit()
      ..check('lib/src/chat/chat_markdown.dart', 'build() => [TRTextVariant.body, ui.TRTextColor.muted];')
      ..check('lib/src/pages/page.dart', 'build() => [AppText.support("ok"),ui.TRTextVariant.body];')
      ..check('lib/src/text_roles.dart', 'build() => [TRTextVariant.label,TRTextColor.muted];');
    expect(audit.issues, hasLength(2));
    expect(audit.issues.first, contains('TRTextColor'));
    expect(audit.issues.last, contains('TRTextVariant'));
  });
  test('semantic gaps, zero, comments and literal strings are allowed', () {
    final audit = _Audit()
      ..check('lib/example.dart', r'''
      import 'ui.dart' as ui show TRSpacing, TRGeneratedSpacing, TRLayoutGap;
      /// [TRSpacing.md] and [ui.TRGeneratedSpacing]
      build() => [
        // Row(spacing: 8)
        /* ui.TRSpacing.sm */
        'TRGeneratedSpacing.sm TRSpacing.md Wrap(runSpacing: 12)',
        const Row(spacing: 0),
        ui.Wrap(spacing: (0.0), runSpacing: -0),
        const ui.Column(spacing: ui.TRLayoutGap.group),
      ];
    ''');
    expect(audit.issues, isEmpty);
    expect(audit.counts, {
      for (final name in _symbols)
        name: const {'Row', 'Wrap', 'Column', 'TRLayoutGap'}.contains(name) ? 1 : 0,
    });
  });

  test('direct, imported, type alias and interpolated references are checked', () {
    final audit = _Audit()
      ..check('lib/other/chat_layout.dart', r'''
      import 'ui.dart' as ui;
      typedef Raw = ui.TRSpacing;
      build() => [TRSpacing.sm, ui.TRSpacing.md, '${ui.TRSpacing.lg}',
        TRGeneratedSpacing.sm, ui.TRGeneratedSpacing.md, const ui.TRGeneratedSpacing()];
    ''');
    expect(audit.counts['TRSpacing'], 4);
    expect(audit.issues.where((s) => s.contains('TRSpacing')), hasLength(4));
    expect(audit.issues.where((s) => s.contains('TRGeneratedSpacing')), hasLength(3));
  });

  test('only layout owners may use public spacing, never generated spacing', () {
    for (final path in _spacingOwners) {
      final audit = _Audit()..check(path, 'build() => [ui.TRSpacing.sm, TRGeneratedSpacing.sm];');
      expect(audit.issues, [contains('TRGeneratedSpacing')], reason: path);
      expect(audit.counts['TRSpacing'], 1);
    }
  });

  test('nonzero numeric gaps are forbidden even in layout owners', () {
    final audit = _Audit()
      ..check('lib/src/product_layout.dart', '''
      build() => [Row(spacing: 8), Wrap(runSpacing: (2.5)),
        Column(spacing: -(4)), ui.Wrap(runSpacing: 1e1)];
    ''');
    expect(audit.issues, [
      contains('for spacing.'),
      contains('for runSpacing.'),
      contains('for spacing.'),
      contains('for runSpacing.'),
    ]);
  });

  test('app layout policy and usage counts', () {
    // Optional read-only baseline: LAYOUT_POLICY_BASELINE_LIB=/other/checkout/app/lib.
    // Identical key order and no absolute paths keep the two JSON records diffable.
    final baseline = Platform.environment['LAYOUT_POLICY_BASELINE_LIB'];
    if (baseline != null && baseline.isNotEmpty) {
      final before = _Audit()..scan(Directory(baseline));
      _logCounts('baseline', before.counts);
    }
    final current = _Audit()..scan(Directory('lib'));
    _logCounts('current', current.counts);
    expect(current.issues, isEmpty, reason: current.issues.join('\n'));
  });
}

void _logCounts(String label, Map<String, int> counts) {
  stdout.writeln('layout-usage $label ${jsonEncode(counts)}');
}
