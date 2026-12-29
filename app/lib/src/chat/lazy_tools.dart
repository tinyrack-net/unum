part of 'chat_page.dart';

/// Identity and cursor live on the snapshot, never on a recycled list cell.
/// This keeps concurrent older-page reads independent of expansion and ensures
/// a replacement snapshot can never receive a stale result.
class _ToolSpan extends _ToolItem {
  _ToolSpan(this.range) : super(range.id, '', null, ok: true);
  final ToolGroupItem range;
  int get count => range.count;
  int get tools => range.tools;
  static const chunk = 20;
  late final rows = List.generate(count, (i) => _LazyTool(this, i), growable: false);
  final _cache = <int, Future<List<_Item>>>{};

  Future<List<_Item>> read(CoreApi api, String id, bool archived, int offset) {
    final first = offset - offset % chunk;
    final cached = _cache.remove(first);
    if (_cache.length >= 4) _cache.remove(_cache.keys.first);
    return _cache[first] =
        cached ??
        api
            .toolSlice(
              id,
              archived: archived,
              start: range.start + first,
              end: range.start + (first + chunk).clamp(0, count),
            )
            .then((rows) => rows.map(_fromTranscript).toList());
  }
}

class _LazyTool extends _ToolItem {
  _LazyTool(this.span, this.offset) : super('step:${span.id}:$offset', '', null, ok: true);
  final _ToolSpan span;
  final int offset;
}

List<_Item> _expandTools(List<_Item> steps) => [
  for (final step in steps)
    if (step is _ToolSpan) ...step.rows else step,
];

extension _DeferredRows on _ConversationTranscriptState {
  Widget _lazyRow(_LazyTool step, Widget Function(_Item) buildRow) {
    final span = step.span;
    final id = widget.archiveId ?? widget.conversation!;
    return StatefulBuilder(
      builder: (context, refresh) {
        final page = span.read(api, id, widget.archiveId != null, step.offset);
        return FutureBuilder<List<_Item>>(
          key: ValueKey((page, step.offset)),
          future: page,
          builder: (context, snapshot) {
            if (snapshot.hasData) return buildRow(snapshot.requireData[step.offset % _ToolSpan.chunk]);
            if (snapshot.hasError) {
              return Center(
                child: TRButton(
                  appearance: AppAction.auxiliary,
                  onPressed: () {
                    span._cache.removeWhere((_, value) => identical(page, value));
                    refresh(() {});
                  },
                  child: Text(context.l10n.routerRetry),
                ),
              );
            }
            return LoadingSlot(buildRow(step));
          },
        );
      },
    );
  }
}
