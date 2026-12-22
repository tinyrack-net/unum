import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

// Syntax-only checks for Unum composition policy. Component-level rules
// belong to tinyrack_ui_check. Unresolved Dart parses non-const calls as
// method invocations, including ordinary widget constructors.
String? _call(Expression? expr) => switch (expr?.unParenthesized) {
  MethodInvocation(:final methodName) => methodName.name,
  InstanceCreationExpression(:final constructorName) => constructorName.type.toSource().split('.').last,
  _ => null,
};

Expression? _arg(Expression? call, String key) {
  final args = switch (call?.unParenthesized) {
    MethodInvocation(:final argumentList) || InstanceCreationExpression(:final argumentList) => argumentList,
    _ => null,
  };
  if (args == null) return null;
  for (final arg in args.arguments.whereType<NamedArgument>()) {
    if (arg.name.lexeme == key) return arg.argumentExpression.unParenthesized;
  }
  return null;
}

class _Contracts extends RecursiveAstVisitor<void> {
  _Contracts(this.report);
  final void Function(AstNode, String) report;
  int collections = 0;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (_call(node) == 'settingsCollection') {
      collections++;
      final page = node.thisOrAncestorMatching((n) => n is Expression && _call(n) == 'SettingsPage');
      final error = _arg(node, 'error');
      if (page is Expression && (error == null || error.toSource() != _arg(page, 'error')?.toSource())) {
        report(node, 'UI-C01 Pass the same error to SettingsPage and settingsCollection.');
      }
      final items = _arg(node, 'items');
      if (items is BinaryExpression && items.operator.lexeme == '??' && items.rightOperand is ListLiteral) {
        report(items, 'UI-C02 Keep items nullable until the first read completes.');
      }
      final skeleton = _arg(node, 'skeleton');
      if (_call(skeleton) == 'LoadingRegion') {
        report(node, 'UI-C03 settingsCollection already supplies LoadingRegion.');
      }
      if (_call(skeleton) == 'LoadingRows' && _arg(skeleton, 'settings')?.toSource() != 'true') {
        report(node, 'UI-C04 Use LoadingRows(settings: true) for settings lists.');
      }
    }
    super.visitMethodInvocation(node);
  }
}

(List<String>, int) _check(String source, String path) {
  final parsed = parseString(content: source, path: path);
  final issues = <String>[];
  final visitor = _Contracts((n, message) {
    final pos = parsed.lineInfo.getLocation(n.offset);
    issues.add('$path:${pos.lineNumber}:${pos.columnNumber} $message');
  });
  parsed.unit.accept(visitor);
  return (issues, visitor.collections);
}

void main() {
  test('settings list state is owned once, including typed and prefixed calls', () {
    const source = '''
      build() => ui.SettingsPage(error: failure, children: [
        ...ui.settingsCollection<Item>(error: null, items: (data ?? const []),
          skeleton: const ui.LoadingRegion(child: Placeholder())),
        ...settingsCollection(items: data, error: failure, skeleton: LoadingRows()),
      ]);
    ''';
    final (issues, count) = _check(source, 'invalid.dart');
    expect(count, 2);
    for (final code in ['UI-C01', 'UI-C02', 'UI-C03', 'UI-C04']) {
      expect(issues.where((issue) => issue.contains(code)), hasLength(1), reason: issues.join('\n'));
    }
  });
  test('valid lists, grids, unrelated widgets, strings and comments stay valid', () {
    const source = '''
      // settingsCollection(skeleton: LoadingRegion())
      build() => SettingsPage(error: failure, children: [
        Text('settingsCollection(items: data ?? [])'), LoadingRegion(child: preview),
        ...settingsCollection(error: (failure), items: data, skeleton: const LoadingRows(settings: true)),
        ...settingsCollection(error: failure, items: matches, skeleton: grid()),
      ]);
    ''';
    final (issues, count) = _check(source, 'valid.dart');
    expect(count, 2);
    expect(issues, isEmpty);
  });
  test('Unum settings collection contracts', () {
    final issues = <String>[];
    final covered = <String>{};
    for (final file in Directory('lib/src/pages').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final (found, count) = _check(file.readAsStringSync(), file.path);
      issues.addAll(found);
      if (count > 0) covered.add(file.uri.pathSegments.last);
    }
    expect(issues, isEmpty, reason: issues.join('\n'));
    expect(
      covered,
      unorderedEquals([
        'environments_page.dart',
        'instructions_page.dart',
        'mcp_page.dart',
        'pods_page.dart',
        'schedules_page.dart',
        'skills_page.dart',
        'vault_page.dart',
      ]),
      reason: 'Review collection ownership and add state coverage for new lists.',
    );
  });
}
