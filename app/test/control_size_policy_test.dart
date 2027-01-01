import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

class _ControlSizes extends RecursiveAstVisitor<void> {
  _ControlSizes(this.report, this.path);
  final String path;
  String get file => path.replaceAll('\\', '/').split('/').last;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final constructor = node.constructorName;
    final type = constructor.type.name.lexeme;
    if (type == 'TRUiDensityScope' && file != 'widgets.dart') {
      report(node, 'Only AppDensity can override UI density.');
    }
    if ((type == 'TRSelectPresentation' && constructor.name?.name == 'sheet') ||
        (type == 'sheet' && constructor.type.importPrefix?.name.lexeme == 'TRSelectPresentation')) {
      report(node, 'Use TRSelectPresentation.adaptive instead of a forced sheet.');
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    if (name == 'sheet' && node.realTarget?.toSource().split('.').last == 'TRSelectPresentation') {
      report(node, 'Use an adaptive select.');
    }
    if (name == 'TRUiDensityScope' && file != 'widgets.dart') {
      report(node, 'Only AppDensity can override the global UI density.');
    }
    if (const {'showTRDrawer', 'showModalBottomSheet', 'showBottomSheet'}.contains(name) &&
        file != 'editor.dart') {
      report(node, 'Choose an adaptive surface instead of a direct sheet.');
    }
    super.visitMethodInvocation(node);
  }

  final void Function(AstNode, String) report;

  void _member(Expression? target, SimpleIdentifier member) {
    final owner = target?.unParenthesized;
    if (owner is Identifier) {
      final type = owner.endToken.lexeme;
      if (type == 'TRAppShellBreakpoint' && file != 'ui_policy.dart') {
        report(owner, 'Use AppUiPolicy for shell layout.');
      }
      if ((type == 'TRUiDensity' || (type == 'UnumSize' && member.name.startsWith('desktop'))) &&
          file != 'widgets.dart') {
        report(owner, 'Use a semantic role instead of a platform or density value.');
      }
    }
    if (owner is Identifier &&
        owner.endToken.lexeme == 'TRUiSize' &&
        const {'md', 'lg', 'xl', 'values'}.contains(member.name)) {
      report(owner, 'Use UnumSize from control_sizes.dart instead of TRUiSize.${member.name}.');
    }
  }

  @override
  void visitDotShorthandPropertyAccess(DotShorthandPropertyAccess node) {
    final argument = node.thisOrAncestorOfType<NamedArgument>();
    if (const {'uiSize', 'controlSize'}.contains(argument?.name.lexeme) &&
        const {'md', 'lg', 'xl', 'sm', 'values'}.contains(node.propertyName.name)) {
      report(node, 'Use UnumSize or an explicit TRVisualSize for an indicator.');
    }
    super.visitDotShorthandPropertyAccess(node);
  }

  // Without resolution, TRUiSize.md and ui.TRUiSize.md have different AST shapes.
  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    _member(node.prefix, node.identifier);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    _member(node.realTarget, node.propertyName);
    super.visitPropertyAccess(node);
  }

  void _metrics(AstNode node, String name) {
    if (name == 'TRGeneratedControlMetrics') {
      report(node, 'Use public control metrics instead of TRGeneratedControlMetrics.');
    }
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    _metrics(node, node.name);
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitNamedType(NamedType node) {
    _metrics(node, node.name.lexeme);
    super.visitNamedType(node);
  }

  @override
  void visitComment(Comment node) {} // Ignore documentation links as well as plain comments.
}

List<String> _check(String source, String path) {
  final parsed = parseString(content: source, path: path);
  final issues = <String>[];
  parsed.unit.accept(
    _ControlSizes((node, message) {
      final pos = parsed.lineInfo.getLocation(node.offset);
      issues.add('$path:${pos.lineNumber}:${pos.columnNumber} $message');
    }, path),
  );
  return issues;
}

void main() {
  test('features cannot infer interaction from shell layout or reset density', () {
    for (final bad in [
      'TRUiDensityScope(child: pane)',
      'const ui.TRUiDensityScope(child: pane)',
      'const TRSelectPresentation.sheet()',
      'TRSelectPresentation.sheet()',
      'ui.TRAppShellBreakpoint.sm',
      'UnumSize.desktopForm',
      'TRUiDensity.standard',
      'showTRDrawer(context: context)',
      'showModalBottomSheet(context: context)',
    ]) {
      expect(_check('build() => $bad;', 'feature.dart'), isNotEmpty, reason: bad);
    }
  });
  test('direct control sizes and values lookups cannot bypass semantic sizing', () {
    for (final prefix in ['', 'ui.']) {
      for (final member in ['md', 'lg', 'xl', 'values[1]', 'values.byName(name)']) {
        final source = 'build() => Button(uiSize: ${prefix}TRUiSize.$member);';
        expect(_check(source, 'invalid.dart'), [contains('Use UnumSize')], reason: source);
      }
    }
  });

  test('dot shorthand does not evade the size policy', () {
    expect(_check('build() => Button(uiSize: .md);', 'invalid.dart'), hasLength(1));
    expect(_check('build() => Scope(controlSize: mobile ? .xl : .lg);', 'invalid.dart'), hasLength(2));
    expect(_check('build() => Shell(breakpoint: .sm);', 'valid.dart'), isEmpty);
  });

  test('generated metrics are not a public control sizing API', () {
    const source = '''
      build() => [
        TRGeneratedControlMetrics.height,
        ui.TRGeneratedControlMetrics.heightOf(size),
        const ui.TRGeneratedControlMetrics(),
      ];
    ''';
    final issues = _check(source, 'invalid.dart');
    expect(issues, hasLength(3), reason: issues.join('\n'));
    expect(issues, everyElement(contains('TRGeneratedControlMetrics')));
  });

  test('semantic sizes, density, unrelated enums and non-code stay valid', () {
    const source = '''
      /// [TRUiSize.md] and [TRGeneratedControlMetrics]
      build(context) => [
        // ui.TRUiSize.xl
        'TRUiSize.lg TRUiSize.values TRGeneratedControlMetrics.height',
        TRVisualSize.sm, AppUiPolicy.shellBreakpoint,
        UnumSize.secondary(context), ui.TRUiDensityScope.resolveSize(context, null),
      ];
    ''';
    expect(_check(source, 'valid.dart'), isEmpty);
  });

  test('Unum feature surfaces use semantic control sizes', () {
    final issues = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.uri.pathSegments.join('/') == 'lib/src/control_sizes.dart') {
        continue;
      }
      issues.addAll(_check(file.readAsStringSync(), file.path));
    }
    expect(issues, isEmpty, reason: issues.join('\n'));
  });
}
