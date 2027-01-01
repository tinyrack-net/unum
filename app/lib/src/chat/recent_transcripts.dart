part of 'chat_page.dart';

/// Owned by one chat page (and therefore one socket session). Entries move
/// out on a hit and back on departure. Never retain a controller, widget,
/// request form, optimistic send or a subscription to the live tail.
class _RecentTranscripts {
  // A reading position must outlive a preview miss (large tool output,
  // pending form, or an older page not kept in the preview).
  final _positions = <String, _ReadingPosition>{};
  _ReadingPosition? takePosition(String id) => _positions.remove(id);
  void rememberPosition(String id, _ReadingPosition? position) {
    if (position == null || id.length > 256) return;
    if (_positions.length >= 64) _positions.remove(_positions.keys.first);
    _positions[id] = position;
  }

  static const maxRows = 128;
  final _entries = <String, _RecentTranscript>{};

  // Keep only absolute turn numbers even when the transcript itself
  // cannot be cached. Opened validates it against the latest turn.
  final _pages = <String, int>{};
  int? takePage(String id) => _pages.remove(id);

  void rememberPage(String id, int? turn) {
    if (turn == null || id.length > 256) return;
    if (_pages.length >= 64) _pages.remove(_pages.keys.first);
    _pages[id] = turn;
  }

  _RecentTranscript? take(String id) => _entries.remove(id);

  void remember(
    String id,
    List<_Item> items,
    int itemStart,
    int turnStart,
    bool running,
    int? origin,
    double? offset,
  ) {
    // Cap both row count and retained payload. Don't serialize large tool
    // calls or images on the navigation path. Unknown payloads are misses.
    if (items.isEmpty || items.length > maxRows || id.length > 256) return;
    var remaining = 512 * 1024;
    bool fits(Object? data, [int depth = 0]) {
      remaining -= 64;
      if (remaining < 0 || depth > 16) return false;
      switch (data) {
        case String():
          remaining -= data.length * 2;
          return remaining >= 0;
        case List():
          return data.every((v) => fits(v, depth + 1));
        case Map():
          return data.entries.every((e) => fits(e.key, depth + 1) && fits(e.value, depth + 1));
        case ResponseUsageTotal():
          return true;
        case ResponseUsageCall():
          return fits(data.model);
        case ChatAttachment():
          return fits([data.id, data.name, data.mime, data.removal]);
        default:
          return data == null || data is num || data is bool;
      }
    }

    final rows = <_Item>[];
    for (final row in items) {
      final allowed = switch (row) {
        _UserItem() => fits(row.text) && fits(row.files),
        _AssistantItem() => fits(row.text) && fits(row.usageCalls) && fits(row.usageTotal),
        _ToolItem() => fits([row.id, row.name, row.arguments, row.output]),
        _ThoughtItem() => true,
        _SummaryItem() => fits([row.id, row.text, row.checkpoint?.model, row.checkpoint?.trigger]),
        _AttachmentItem() => fits(row.file),
        _ImageItem() => (remaining -= row.bytes.length) >= 0,
        // In particular, never show stale approvals or subagent controls.
        _RequestItem() ||
        _RunItem() ||
        _TaskItem() ||
        _CommandItem() ||
        _NoticeItem() ||
        _ErrorItem() => false,
      };
      if (!allowed) return;
      rows.add(
        row is _AssistantItem
            ? _AssistantItem(row.text, usageCalls: row.usageCalls, usageTotal: row.usageTotal)
            : row,
      );
    }
    if (_entries.length >= 8) _entries.remove(_entries.keys.first);
    _entries[id] = _RecentTranscript(rows, itemStart, turnStart, running, origin, offset);
  }
}

class _RecentTranscript {
  const _RecentTranscript(this.items, this.itemStart, this.turnStart, this.running, this.origin, this.offset);
  final List<_Item> items;
  final int itemStart, turnStart;
  final bool running;
  final int? origin;
  final double? offset;
}

// The coordinate system is the top of one raw row, even in a split turn. Keep only
// bounded identity metadata, never the transcript, attachments or form data.
class _ReadingPosition {
  const _ReadingPosition(this.index, this.turn, this.first, this.offset, this.signature);
  final int index, turn, first, signature;
  final double offset;

  // Never hash an entire image or a multi-megabyte tool result. Mutable
  // streaming fields must not invalidate a position on reconnect.
  static int identify(_Item item) => Object.hash(item.runtimeType, switch (item) {
    _UserItem() => Object.hash(item.text, Object.hashAll(item.files.map((f) => f.id))),
    _AssistantItem() => item.text.substring(0, item.text.length.clamp(0, 64)),
    _ToolItem() => item.id,
    _RunItem() => item.run.id,
    _RequestItem() => item.id,
    _SummaryItem() => item.id,
    _ThoughtItem() => item.seconds,
    _AttachmentItem() => item.file.id,
    _ImageItem() => item.bytes.length,
    _ErrorItem() => item.message,
    _CommandItem() || _NoticeItem() || _TaskItem() => null,
  });

  bool matches(List<_Item> rows, int start, int turnStart) {
    final i = rows.localIndex(index - start);
    if (i < 0 || i >= rows.length) return false;
    return identify(rows[i]) == signature && turn == turnStart + rows.take(i).whereType<_UserItem>().length;
  }
}
