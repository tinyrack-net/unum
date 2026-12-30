import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

// Without resolution, Foo.named() may be a method invocation, while
// const Foo.named() and Foo<T>.named() are constructor expressions.
String? _widget(AstNode? node) {
  if (node is InstanceCreationExpression) return node.constructorName.type.name.lexeme;
  if (node is! MethodInvocation) return null;
  final target = switch (node.target) {
    SimpleIdentifier(:final name) => name,
    PrefixedIdentifier(:final identifier) => identifier.name,
    _ => null,
  };
  return target != null && target.startsWith('TR') ? target : node.methodName.name;
}

Expression? _arg(AstNode? node, String name) {
  final args = switch (node) {
    InstanceCreationExpression(:final argumentList) || MethodInvocation(:final argumentList) => argumentList,
    _ => null,
  };
  if (args == null) return null;
  for (final arg in args.arguments.whereType<NamedArgument>()) {
    if (arg.name.lexeme == name) return arg.argumentExpression.unParenthesized;
  }
  return null;
}

// Only follow immutable locals in the same block. Mutable state initialized
// to true is not proof that an editor is always dirty or always valid.
Expression _local(Expression expression) {
  final value = expression.unParenthesized;
  if (value is SimpleIdentifier) {
    final block = value.thisOrAncestorOfType<Block>();
    if (block == null) return value;
    for (final statement in block.statements.whereType<VariableDeclarationStatement>()) {
      if (statement.end > value.offset) break;
      final vars = statement.variables;
      if (!vars.isFinal && !vars.isConst) continue;
      for (final variable in vars.variables) {
        if (variable.name.lexeme == value.name && variable.initializer != null) {
          return _local(variable.initializer!);
        }
      }
    }
  }
  return value;
}

// Three-valued folding: unknown is not true, even for a create flow.
bool? _constant(Expression expression) {
  final e = _local(expression);
  if (e is BooleanLiteral) return e.value;
  if (e is PrefixExpression && e.operator.lexeme == '!') {
    final value = _constant(e.operand);
    return value == null ? null : !value;
  }
  if (e is ConditionalExpression) {
    final yes = _constant(e.thenExpression);
    final no = _constant(e.elseExpression);
    return switch (_constant(e.condition)) {
      true => yes,
      false => no,
      null => yes == no ? yes : null,
    };
  }
  if (e is BinaryExpression) {
    final left = _constant(e.leftOperand);
    final right = _constant(e.rightOperand);
    return switch (e.operator.lexeme) {
      '||' =>
        left == true || right == true
            ? true
            : left == false
            ? right
            : null,
      '&&' =>
        left == false || right == false
            ? false
            : left == true
            ? right
            : null,
      '==' when left != null && right != null => left == right,
      '!=' when left != null && right != null => left != right,
      _ => null,
    };
  }
  return null;
}

// Inspect row roots, not descendants: a trailing action next to a value is
// not a button card. Don't flatten unrelated actions in builders or fields.
Iterable<Expression> _rows(AstNode? node) sync* {
  if (node is IfElement) {
    yield* _rows(node.thenElement);
    yield* _rows(node.elseElement);
  } else if (node is ForElement) {
    yield* _rows(node.body);
  } else if (node is SpreadElement) {
    yield* _rows(node.expression);
  } else if (node is Expression) {
    final e = _local(node);
    if (e is ListLiteral) {
      for (final item in e.elements) {
        yield* _rows(item);
      }
    } else if (e is ConditionalExpression) {
      yield* _rows(e.thenExpression);
      yield* _rows(e.elseExpression);
    } else if (const {
      'Align',
      'Center',
      'Padding',
      'Expanded',
      'SizedBox',
      'Semantics',
    }.contains(_widget(e))) {
      yield* _rows(_arg(e, 'child'));
    } else {
      yield e;
    }
  }
}

bool _button(Expression e) {
  final type = _widget(e);
  if (const {'TRButton', 'TRIconButton', 'TRSettingsAction'}.contains(type)) return true;
  if (!const {'TRActionGroup', 'Row', 'Wrap', 'Column', 'TRFlowColumn'}.contains(type)) return false;
  final children = _rows(_arg(e, 'children')).toList();
  return children.isNotEmpty && children.every(_button);
}

bool _inside(AstNode node, Set<String> names) {
  for (var p = node.parent; p != null; p = p.parent) {
    if (names.contains(_widget(p))) return true;
  }
  return false;
}

class _Contracts extends RecursiveAstVisitor<void> {
  _Contracts(this.report);
  final void Function(AstNode, String) report;

  @override
  void visitArgumentList(ArgumentList node) {
    final call = node.parent!;
    final name = _widget(call);
    if (name == 'Editing') {
      for (final flag in ['dirty', 'valid']) {
        final value = _arg(call, flag);
        if (value == null) {
          report(call, 'Editing: missing $flag');
        } else if (_constant(value) == true) {
          report(value, 'Editing: $flag is always true');
        }
      }
    }
    if (const {
          'TRSettingsForm',
          'TRSettingsGroup',
          'TRNavigationRow',
          'TRSettingsAction',
          'TRButton',
          'TRIconButton',
        }.contains(name) &&
        !_inside(call, const {
          'showTRDialog',
          'showDialog',
          'showTRSheet',
          'showModalBottomSheet',
          'TRDialog',
          'TRSheet',
          'TRAdaptivePanel',
        })) {
      if (name == 'TRSettingsForm' || name == 'TRSettingsGroup') {
        final rows = _rows(_arg(call, 'children')).toList();
        if (rows.isNotEmpty && rows.every(_button)) {
          report(call, '$name: button-only card');
        } else if (rows.any((e) => _widget(e) == 'TRSelect') && rows.any(_button)) {
          report(call, '$name: selection with separate button row');
        }
      } else {
        _checkDanger(call);
      }
    }
    super.visitArgumentList(node);
  }

  void _checkDanger(AstNode call) {
    // Inline item removal and bulk toolbar commands are not page actions.
    final slot = call.thisOrAncestorOfType<NamedArgument>();
    if (slot?.name.lexeme == 'trailing') return;
    // Signing out of this session is not destructive entity management.
    if (_widget(call) == 'TRNavigationRow' &&
        _arg(call, 'onPressed')?.toSource() == 'widget.session.signOut' &&
        _arg(call, 'label')?.toSource() == 'AppText.dangerAction(l.settingsSignOut)') {
      return;
    }
    final label = _rows(_arg(call, 'label') ?? _arg(call, 'child'));
    final danger = label.any(
      (e) =>
          e is MethodInvocation &&
          e.target?.toSource() == 'AppText' &&
          const {'destructive', 'dangerAction'}.contains(e.methodName.name),
    );
    final intent = _rows(_arg(call, 'intent'))
        .any((e) => const {'AppAction.destructive', 'TRIntent.danger', '.danger'}.contains(e.toSource()));
    if (danger || intent || _arg(call, 'appearance')?.toSource() == 'AppAction.editorRemoval') {
      report(call, 'use settingsDangerRow or SettingsDangerZone');
    }
  }
}

List<String> _check(String source) {
  final result = parseString(content: source);
  final issues = <String>[];
  result.unit.accept(
    _Contracts((node, message) {
      issues.add('${result.lineInfo.getLocation(node.offset)}: $message');
    }),
  );
  return issues;
}

void main() {
  test('settings UX contracts cover all page sources including new subdirectories', () {
    final files =
        Directory('lib/src/pages')
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);
    final issues = [
      for (final file in files)
        for (final issue in _check(file.readAsStringSync())) '${file.path}:$issue',
    ];
    expect(issues, isEmpty, reason: issues.join('\n'));
  });

  test('Editing requires both gates and rejects unconditional expressions', () {
    final issues = _check('''
      void build() {
        const always = true;
        Editing(save: null);
        const ui.Editing(dirty: (true), valid: !false);
        ui.Editing(dirty: changed || always, valid: busy ? true : true);
      }
    ''');
    for (final flag in ['dirty', 'valid']) {
      expect(issues.where((s) => s.endsWith('missing $flag')), hasLength(1));
      expect(issues.where((s) => s.endsWith('$flag is always true')), hasLength(2));
    }
  });

  test('rejects isolated commands and the old profile picker plus open row', () {
    for (final card in ['TRSettingsForm', 'TRSettingsGroup']) {
      expect(_check('final x = const $card(children:[Center(child: TRButton())]);'), [
        contains('button-only'),
      ]);
      expect(
        _check('''final x = $card(children:[
        TRSelect<String>.controlled(value: id),
        if (ready) TRActionGroup(children:[TRButton(onPressed: open)]),
      ]);'''),
        [contains('selection with separate button')],
      );
    }
  });

  test('rejects hand-built destructive rows and buttons', () {
    for (final widget in [
      'TRNavigationRow(label: disabled ? Text(label) : AppText.destructive(label))',
      'TRNavigationRow(label: AppText.dangerAction(label))',
      'TRButton(intent: AppAction.destructive)',
      'TRButton(intent: TRIntent.danger)',
    ]) {
      expect(_check('final x = $widget;'), [contains('settingsDangerRow or SettingsDangerZone')]);
    }
  });

  test('permits state gates, ordinary rows, inline actions, shared danger UI and dialogs', () {
    expect(
      _check('''
      void build() {
        TRNavigationRow(label: AppText.dangerAction(l.settingsSignOut), onPressed: widget.session.signOut);
        var valid = true;
        Editing(dirty: changed, valid: valid);
        const Editing(dirty: false, valid: false);
        TRSettingsGroup(children:[TRNavigationRow.staticContent(
          trailing: TRButton(intent: AppAction.destructive))]);
        TRSettingsForm(children:[TRSelect<int>.controlled(), TRTextField()]);
        TRSettingsGroup(children:[settingsDangerRow(label: title)]);
        SettingsDangerZone(actions: actions);
        showTRDialog(builder: (_) => TRSettingsForm(children:[TRButton(intent: AppAction.destructive)]));
      }
    '''),
      isEmpty,
    );
  });
}
