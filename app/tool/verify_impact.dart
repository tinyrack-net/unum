// Syntax-only estimate: identifier spelling is not resolved identity or coverage.
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

({CompilationUnit unit, int length})? parse(File file) {
  try {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file) return null;
    final source = file.readAsStringSync();
    final result = parseString(content: source, throwIfDiagnostics: false);
    return result.errors.isEmpty ? (unit: result.unit, length: source.length) : null;
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

// Prefer members over the enclosing type. Keep the owner as an additional
// possible reference (e.g. a test constructing a widget with a private method).
Set<String> names(AstNode node) => switch (node) {
  ClassDeclaration n => {n.namePart.typeName.lexeme},
  EnumDeclaration n => {n.namePart.typeName.lexeme},
  ExtensionTypeDeclaration n => {n.namePart.typeName.lexeme},
  ExtensionDeclaration n => {?n.name?.lexeme},
  MixinDeclaration n => {n.name.lexeme},
  TypeAlias n => {n.name.lexeme},
  FunctionDeclaration n => {n.name.lexeme},
  TopLevelVariableDeclaration n => {for (final v in n.variables.variables) v.name.lexeme},
  MethodDeclaration n => {n.name.lexeme},
  FieldDeclaration n => {for (final v in n.fields.variables) v.name.lexeme},
  ConstructorDeclaration n => {?n.name?.lexeme},
  _ => {},
};

class Impact {
  final symbols = <String>{};
  int declarations = 0;
  int lines = 0;
  int unknown = 0;

  void inspect(File file, List<dynamic>? ranges) {
    final parsed = parse(file);
    if (parsed == null || (ranges != null && ranges.isEmpty)) {
      unknown++;
      return;
    }
    final unit = parsed.unit;
    final info = unit.lineInfo;
    final changed = <int>{};
    var incomplete = false;
    if (ranges == null) {
      final last = info.getLocation(parsed.length > 0 ? parsed.length - 1 : 0).lineNumber;
      for (var i = 1; i <= last; i++) {
        changed.add(i);
      }
    } else {
      for (final range in ranges) {
        final start = range[0] as int;
        final count = range[1] as int;
        if (count == 0) incomplete = true;
        for (var i = start; i < start + count; i++) {
          changed.add(i);
        }
      }
    }
    lines += changed.length;
    final unmapped = {...changed};
    Set<int> overlap(AstNode node, Set<int> input) {
      final first = info.getLocation(node.offset).lineNumber;
      final last = info.getLocation(node.end - 1).lineNumber;
      return input.where((line) => first <= line && line <= last).toSet();
    }

    for (final decl in unit.declarations) {
      final hits = overlap(decl, changed);
      if (hits.isEmpty) continue;
      final owner = names(decl);
      final remaining = {...hits};
      for (final body in decl.childEntities) {
        final members = switch (body) {
          ClassBody b => b.members,
          EnumBody b => b.members,
          _ => const <ClassMember>[],
        };
        for (final member in members) {
          final touched = overlap(member, hits);
          if (touched.isEmpty) continue;
          final refs = {...owner, ...names(member)};
          if (refs.isEmpty) continue;
          declarations++;
          symbols.addAll(refs);
          remaining.removeAll(touched);
          unmapped.removeAll(touched);
        }
      }
      if (remaining.isNotEmpty && owner.isNotEmpty) {
        declarations++;
        symbols.addAll(owner);
        unmapped.removeAll(remaining);
      }
    }
    if (incomplete || changed.isEmpty || unmapped.isNotEmpty) unknown++;
  }

  bool mentions(CompilationUnit unit) {
    for (var token = unit.beginToken; !token.isEof; token = token.next!) {
      if (token.isIdentifier && symbols.contains(token.lexeme)) return true;
    }
    return false;
  }
}

Future<void> main() async {
  final changes = jsonDecode(await stdin.transform(utf8.decoder).join()) as Map<String, dynamic>;
  final impact = Impact();
  for (final entry in changes.entries) {
    final path = entry.key;
    if (!path.startsWith('app/') || path.split('/').contains('..') || path.contains('\\')) {
      impact.unknown++;
      continue;
    }
    // Only library symbols predict consumers. A changed test is its own
    // candidate; indexing test entrypoints (main) would match every suite.
    if (path.startsWith('app/lib/')) {
      impact.inspect(File(path.substring(4)), entry.value as List<dynamic>?);
    } else if (!path.startsWith('app/test/') ||
        !path.endsWith('_test.dart') ||
        !File(path.substring(4)).existsSync()) {
      impact.unknown++;
    }
  }
  var candidates = 0, tests = 0, unknownTests = 0;
  for (final file in Directory('test').listSync(recursive: true, followLinks: false).whereType<File>()) {
    if (!file.path.endsWith('_test.dart')) continue;
    tests++;
    final parsed = parse(file);
    if (parsed == null) unknownTests++;
    if (changes.containsKey('app/${file.path.replaceAll('\\', '/')}') ||
        (parsed != null && impact.mentions(parsed.unit))) {
      candidates++;
    }
  }
  stdout.writeln(
    jsonEncode({
      'lines': impact.lines,
      'declarations': impact.declarations,
      'symbols': impact.symbols.length,
      'candidates': candidates,
      'tests': tests,
      'unknown': impact.unknown,
      'unknownTests': unknownTests,
    }),
  );
}
