/// UTF-16 offsets into the original snapshot, also used for search hits.
/// Prefer real line breaks, but bound both long lines and runs of tiny lines.
class TextBlocks {
  TextBlocks(this.source) {
    final group = source.length > 65536 || '\n'.allMatches(source).take(2048).length == 2048;
    simple = !group;
    var line = 1;
    var start = 0;
    while (start < source.length) {
      starts.add(start);
      lines.add(line);
      final limit = (start + maxChars).clamp(0, source.length);
      var end = start;
      var lastBreak = start;
      while (end < limit) {
        if (source.codeUnitAt(end++) == 10) {
          lastBreak = end;
          line++;
          if (!group || line - lines.last >= 64) break;
        }
      }
      if (end < source.length) {
        if (lastBreak > start) {
          end = lastBreak;
        } else {
          simple = false;
          if (source.codeUnitAt(end - 1) == 13 && source.codeUnitAt(end) == 10) end--;
        }
      }
      if (end < source.length && (source.codeUnitAt(end - 1) & 0xfc00) == 0xd800) end--;
      start = end;
    }
    if (source.isEmpty || source.endsWith('\n')) {
      starts.add(start);
      lines.add(line);
    }
  }
  static const maxChars = 4096;
  final String source;
  late bool simple;
  final starts = <int>[];
  final lines = <int>[];
  int end(int i) {
    if (i + 1 == starts.length) return source.length;
    final next = starts[i + 1];
    return source.codeUnitAt(next - 1) == 10 ? next - 1 : next;
  }

  String text(int i) => source.substring(starts[i], end(i));
}
