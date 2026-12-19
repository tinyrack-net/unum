import 'package:path/path.dart' as p;
import 'package:re_editor/re_editor.dart';

String documentReference(String current, String target) {
  final relative = p.posix.relative(target, from: current.isEmpty ? '.' : p.posix.dirname(current));
  return relative
      .split('/')
      .map((part) => Uri.encodeComponent(part).replaceAll('(', '%28').replaceAll(')', '%29'))
      .join('/');
}

String? resolveReference(String current, String href) {
  final uri = Uri.tryParse(href);
  if (uri == null || uri.hasScheme || uri.hasAuthority || uri.path.isEmpty || uri.path.startsWith('/')) {
    return null;
  }
  try {
    return p.posix.normalize(
      p.posix.join(current.isEmpty ? '.' : p.posix.dirname(current), uri.pathSegments.join('/')),
    );
  } on FormatException {
    return null;
  }
}

CodeLineSelection _range(int line, int offset, int end, int last) =>
    CodeLineSelection(baseIndex: line, baseOffset: offset, extentIndex: end, extentOffset: last);

/// Each command replaces one range, so a single undo restores the original text.
extension DocumentCommands on CodeLineEditingController {
  bool surrounded(String marker) {
    final s = selection;
    if (!startLine.text.substring(0, s.startOffset).endsWith(marker) ||
        !endLine.text.substring(s.endOffset).startsWith(marker)) {
      return false;
    }
    if (marker != '*') return true;
    return RegExp(r'\*+$').firstMatch(startLine.text.substring(0, s.startOffset))!.group(0)!.length.isOdd;
  }

  void surround(String marker) {
    final s = selection;
    final remove = surrounded(marker);
    final delta = remove ? -marker.length : marker.length;
    final inner = selectedText;
    if (remove) {
      replaceSelection(inner, _range(s.startIndex, s.startOffset + delta, s.endIndex, s.endOffset - delta));
    } else {
      replaceSelection('$marker$inner$marker');
    }
    selection = _range(
      s.startIndex,
      s.startOffset + delta,
      s.endIndex,
      s.endOffset + (s.isSameLine ? delta : 0),
    );
  }

  void insertLink({String? target, String? label}) {
    final s = selection;
    final name = selectedText.isEmpty ? (label ?? '') : selectedText;
    final url = target ?? 'https://';
    replaceSelection('[$name]($url)');
    if (target != null) return;
    final cursor = selection.end;
    selection = name.isEmpty
        ? _range(s.startIndex, s.startOffset + 1, s.startIndex, s.startOffset + 1)
        : _range(cursor.index, cursor.offset - url.length - 1, cursor.index, cursor.offset - 1);
  }

  void fencedBlock() {
    final s = selection;
    final before = s.startOffset == 0 ? '' : '\n';
    final after = s.endOffset == endLine.length ? '' : '\n';
    replaceSelection('$before```\n$selectedText\n```$after');
    final first = s.startIndex + (before.isEmpty ? 1 : 2);
    selection = _range(
      first,
      0,
      first + s.endIndex - s.startIndex,
      s.endOffset - (s.isSameLine ? s.startOffset : 0),
    );
  }

  // The editor's Tab command replaces a partial single-line selection. The
  // toolbar always indents the line and never replaces the selected words.
  void indentLines() {
    final s = selection;
    if (s.isSameLine) {
      final indent = options.indent;
      replaceSelection(indent, CodeLineSelection.collapsed(index: s.startIndex, offset: 0));
      selection = _range(
        s.startIndex,
        s.startOffset + indent.length,
        s.endIndex,
        s.endOffset + indent.length,
      );
    } else {
      applyIndent();
    }
  }

  void prefixLines(String prefix, {RegExp? replace, bool numbered = false}) {
    final s = selection;
    final end = !s.isSameLine && s.endOffset == 0 ? s.endIndex - 1 : s.endIndex;
    final lines = [for (var i = s.startIndex; i <= end; i++) codeLines[i].text];
    final remove = lines.every(
      (line) => numbered ? RegExp(r'^\d+\. ').hasMatch(line.trimLeft()) : line.trimLeft().startsWith(prefix),
    );
    final result = <String>[];
    for (final (i, line) in lines.indexed) {
      final body = line.trimLeft();
      final indent = line.substring(0, line.length - body.length);
      final marker = numbered ? '${i + 1}. ' : prefix;
      final rest = replace != null
          ? body.replaceFirst(replace, '')
          : remove
          ? body.substring(prefix.length)
          : body;
      result.add('$indent${remove ? '' : marker}$rest');
    }
    replaceSelection(result.join('\n'), _range(s.startIndex, 0, end, lines.last.length));
    if (s.isCollapsed) {
      final offset = (s.startOffset + result.first.length - lines.first.length).clamp(0, result.first.length);
      selection = CodeLineSelection.collapsed(index: s.startIndex, offset: offset);
    } else {
      selection = _range(s.startIndex, 0, end, result.last.length);
    }
  }
}
