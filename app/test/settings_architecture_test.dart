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

// Exact CoreApi command names: prefix matching would also reject reads like
// settings queries. Syntax alone cannot follow wrappers or resolve aliases.
const _commands = {
  'oidc',
  'setup',
  'login',
  'viewer',
  'logout',
  'changePassword',
  'requestDeviceUpdate',
  'revokeSession',
  'diagnostics',
  'branch',
  'markConversationRead',
  'archiveConversation',
  'restoreConversation',
  'setArchiveDays',
  'deleteConversation',
  'stopSubagent',
  'scheduleSettings',
  'createSchedule',
  'changeSchedule',
  'setNoteAccess',
  'saveNote',
  'deleteNote',
  'createProject',
  'renameProject',
  'deleteProject',
  'startAccount',
  'checkConnection',
  'saveConnection',
  'updateProvider',
  'deleteProvider',
  'setDefaultModel',
  'resetBrowser',
  'replaceSecret',
  'deleteSecret',
  'importCapsule',
  'updateCapsuleMetadata',
  'manageCapsule',
  'setCapsulePermissions',
  'capsuleHttp',
  'runCapsule',
  'saveCapsuleSources',
  'uninstallCapsule',
  'setRetention',
  'keepFile',
  'deleteFile',
  'uploadAttachment',
  'discardAttachment',
  'saveSkill',
  'setSkillEnabled',
  'deleteSkill',
  'importSkill',
  'setSkillAccess',
  'addMcpServer',
  'setMcpToken',
  'setMcpEnabled',
  'refreshMcp',
  'deleteMcp',
  'connectMcp',
  'setMcpAccess',
  'savePolicy',
  'savePrompts',
  'resetPrompts',
  'updateEnvMcp',
  'createEnv',
  'setEnvDetails',
  'setEnvEnabled',
  'deleteEnv',
};

class _ReadBody extends RecursiveAstVisitor<void> {
  _ReadBody(this.reject);
  final void Function(SimpleIdentifier) reject;

  // Registering a callback is not executing its commands on retry.
  @override
  void visitFunctionExpression(FunctionExpression node) {}

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final args = node.argumentList.arguments;
    if (_commands.contains(name) ||
        (name == 'instructions' &&
            args.isNotEmpty &&
            args.first.argumentExpression.unParenthesized is! NullLiteral)) {
      reject(node.methodName);
    }
    super.visitMethodInvocation(node);
  }
}

class _Contracts extends RecursiveAstVisitor<void> {
  _Contracts(this.report);
  final void Function(AstNode, String) report;
  int collections = 0;

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    super.visitFieldDeclaration(node);
    final fields = node.fields;
    if (node.isStatic || fields.isFinal || fields.isConst) return;
    final owner = node.thisOrAncestorMatching((n) => n is ClassDeclaration || n is MixinDeclaration);
    final types = switch (owner) {
      ClassDeclaration() => owner.withClause?.mixinTypes,
      MixinDeclaration() => owner.onClause?.superclassConstraints,
      _ => null,
    };
    if (types == null || !types.any((type) => type.name.lexeme == 'CommandLane')) return;
    for (final field in fields.variables) {
      if (!const {'busy', 'saving', '_busy', '_saving'}.contains(field.name.lexeme)) continue;
      final boolean = switch (fields.type) {
        NamedType(:final name) => name.lexeme == 'bool',
        null => field.initializer?.unParenthesized is BooleanLiteral,
        _ => false,
      };
      if (boolean) {
        report(field, 'UI-A01 Derive ${field.name.lexeme} from CommandLane instead of storing it.');
      }
    }
  }

  void _read(Expression task) {
    void reject(SimpleIdentifier name) =>
        report(name, 'UI-A02 ${name.name} must not run in retryable runRead.');
    if (task is FunctionExpression) {
      task.body.accept(_ReadBody(reject));
      return;
    }
    final tearOff = switch (task) {
      SimpleIdentifier() => task,
      PrefixedIdentifier() => task.identifier,
      PropertyAccess() => task.propertyName,
      _ => null,
    };
    if (tearOff != null && _commands.contains(tearOff.name)) reject(tearOff);
  }

  void _editor(Expression node) {
    final name = _call(node);
    if (name == 'AppEditor') {
      final changed = _arg(node, 'changed');
      final fields = _arg(node, 'fields');
      if ((changed == null || changed is BooleanLiteral) &&
          (fields == null || (fields is SetOrMapLiteral && fields.elements.isEmpty))) {
        report(node, 'UI-E01 Compare the draft to its opening values via changed or fields.');
      }
    }
    if (name != 'TRTextField' && name != 'TRTextarea') return;
    final owner = node.thisOrAncestorMatching(
      (n) => n is Expression && const {'AppEditor', 'TRDialog'}.contains(_call(n)),
    );
    if (owner is! Expression || _call(owner) != 'TRDialog') return;
    // A query only filters existing content. Never exempt multiline drafts.
    if (name == 'TRTextField' && _arg(node, 'textInputAction')?.toSource() == 'TextInputAction.search') {
      return;
    }
    report(node, 'UI-E02 Use AppEditor for draft fields, not a plain TRDialog.');
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _editor(node);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _editor(node);
    if (node.methodName.name == 'runRead' && node.argumentList.arguments.isNotEmpty) {
      _read(node.argumentList.arguments.first.argumentExpression.unParenthesized);
    }
    if (node.methodName.name == 'runThenRead' && node.argumentList.arguments.length >= 2) {
      _read(node.argumentList.arguments[1].argumentExpression.unParenthesized);
    }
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
  test('only reconciliation can be replayed', () {
    final (issues, _) = _check(
      'void f(){runThenRead(() => api.deleteFile(id), load); runThenRead(save, () => api.deleteFile(id));}',
      'actions.dart',
    );
    expect(issues, hasLength(1));
    expect(issues.single, contains('UI-A02'));
  });
  test('dialogs cannot drop edited values or hard-code a clean draft', () {
    const source = '''
      build() => [
        AppEditor(content: field),
        const ui.AppEditor(changed: false, fields: {}),
        ui.TRDialog(content: Column(children: [ui.TRTextField(), const ui.TRTextarea()])),
        const TRDialog(content: TRTextField()),
      ];
    ''';
    final (issues, _) = _check(source, 'invalid.dart');
    expect(issues.where((s) => s.contains('UI-E01')), hasLength(2));
    expect(issues.where((s) => s.contains('UI-E02')), hasLength(3));
  });
  test('draft tracking, search and read-only dialogs are distinct', () {
    const source = '''
      build() => [
        AppEditor(changed: title != original, content: TRTextarea()),
        AppEditor(fields: {controller: original}, content: TRTextField()),
        TRDialog(content: TRTextField(textInputAction: TextInputAction.search)),
        TRDialog(content: Text('TRTextarea()')),
      ];
    ''';
    expect(_check(source, 'valid.dart').$1, isEmpty);
  });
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
  test('CommandLane states and constrained mixins cannot own parallel busy flags', () {
    const source = '''
      class Page extends State<View> with LiveResources, ui.CommandLane<View> {
        bool busy = false, _saving = false;
      }
      mixin Editor<T> on State<T>, CommandLane<T> {
        late bool saving;
        var _busy = (false);
      }
    ''';
    final (issues, _) = _check(source, 'invalid.dart');
    expect(issues, hasLength(4));
    for (final flag in ['busy', '_saving', 'saving', '_busy']) {
      expect(issues, contains(contains('UI-A01 Derive $flag from')));
    }
  });
  test('retryable reads reject direct CoreApi commands and command tear-offs', () {
    const source = '''
      load() {
        runRead(() => api.setMcpEnabled(id, true));
        this.runRead((() async {
          await widget.session.api.savePolicy(policy);
          if (confirmed) await api.deleteSecret(id);
          await changeSchedule(task, 'pause');
          await api.instructions(draft);
          await api.manageCapsule(card, 'remove');
        }));
        runRead(api.resetBrowser);
      }
    ''';
    final (issues, _) = _check(source, 'invalid.dart');
    for (final command in [
      'setMcpEnabled',
      'savePolicy',
      'deleteSecret',
      'changeSchedule',
      'instructions',
      'manageCapsule',
      'resetBrowser',
    ]) {
      expect(issues, contains(contains('UI-A02 $command must')));
    }
  });
  test('derived flags, unrelated state and commands outside retryable reads stay valid', () {
    const source = '''
      class Other extends State<View> { bool _busy = false; }
      class Page extends State<View> with CommandLane {
        bool get busy => commandBusy;
        final bool saving = false;
        String _saving = 'busy';
        load() {
          bool _busy = false;
          runRead(() async {
            await api.instructions();
            await api.scheduleHistory(id, offset);
            await api.previewSchedule(trigger);
            register(() => api.deleteSecret(id));
          });
          runRead(api.policy);
          runCommand(() => api.savePolicy(policy));
          run(() => api.setMcpEnabled(id, true));
        }
      }
    ''';
    expect(_check(source, 'valid.dart').$1, isEmpty);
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
        'browser_page.dart',
        'environments_page.dart',
        'instructions_page.dart',
        'mcp_page.dart',
        'notes_page.dart',
        'prompts_page.dart',
        'system_prompts_page.dart',
        'capsule_viewer.dart',
        'schedules_page.dart',
        'skills_page.dart',
        'vault_page.dart',
      ]),
      reason: 'Review collection ownership and add state coverage for new lists.',
    );
  });
}
