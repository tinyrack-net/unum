import 'dart:typed_data';

import 'package:highlight/highlight.dart' as syntax;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';

/// Read-only snapshots. No capsule renderer or execution permission is involved.
Future<void> showCapsuleSourceReview(
  BuildContext context, {
  required String title,
  required Map<String, String> before,
  required Map<String, String> after,
  required bool comparison,
}) async {
  await showTRDialog<void>(
    context: context,
    builder: (_) => _Review(title, comparison ? before : const {}, after, comparison),
  );
}

class _Review extends StatefulWidget {
  const _Review(this.title, this.before, this.after, this.comparison);
  final String title;
  final Map<String, String> before, after;
  final bool comparison;
  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  late final paths = {...widget.before.keys, ...widget.after.keys}.toList()..sort();
  late final changed = paths.where((p) => widget.before[p] != widget.after[p]).toList();
  late bool onlyChanges = widget.comparison && changed.isNotEmpty;
  List<String> get visible => onlyChanges ? changed : paths;
  late String? selected = visible.firstOrNull;
  bool detail = false, diff = true;
  double ratio = .26;

  Widget status(String path) {
    final l = context.l10n;
    final (name, variant) = !widget.before.containsKey(path)
        ? (l.reviewSourceAdded, TRStatusVariant.success)
        : !widget.after.containsKey(path)
        ? (l.reviewSourceDeleted, TRStatusVariant.danger)
        : widget.before[path] == widget.after[path]
        ? (l.reviewSourceUnchanged, TRStatusVariant.neutral)
        : (l.reviewSourceModified, TRStatusVariant.info);
    return TRBadge(variant: variant, uiSize: TRUiSize.sm, child: Text(name));
  }

  List<TRTreeNavItem<String>> nodes(List<String> entries, [String prefix = '', int depth = 0]) {
    final dirs = <String, List<String>>{};
    final leaves = <TRTreeNavItem<String>>[];
    for (final path in entries) {
      final name = path.substring(prefix.length);
      final slash = name.indexOf('/');
      if (slash > 0 && depth < 4) {
        (dirs[name.substring(0, slash)] ??= []).add(path);
      } else {
        leaves.add(
          TRTreeNavLeaf(
            value: path,
            label: Text(name, overflow: TextOverflow.ellipsis),
            leading: const Icon(LucideIcons.fileCode),
            trailing: widget.comparison ? status(path) : null,
          ),
        );
      }
    }
    return [
      for (final dir in dirs.entries)
        TRTreeNavGroup(
          value: '$prefix${dir.key}/',
          label: Text(dir.key),
          leading: const Icon(LucideIcons.folder),
          initiallyExpanded: true,
          children: nodes(dir.value, '$prefix${dir.key}/', depth + 1),
        ),
      ...leaves,
    ];
  }

  Widget files(bool compact) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.medium,
      children: [
        if (widget.comparison)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: _choice(
              l.reviewSourceChanged,
              l.reviewSourceAll,
              onlyChanges,
              (v) => setState(() {
                onlyChanges = v;
                if (!visible.contains(selected)) selected = visible.firstOrNull;
              }),
            ),
          )
        else
          TRText('${l.sourceFiles} · ${paths.length}', variant: TRTextVariant.headingSm),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: TRText(
                    onlyChanges ? l.reviewSourceNoChanges : l.reviewSourceNoFiles,
                    color: TRTextColor.muted,
                  ),
                )
              : SingleChildScrollView(
                  primary: false,
                  child: TRTreeNav<String>.controlled(
                    key: ValueKey(onlyChanges),
                    explorer: true,
                    semanticLabel: l.sourceFiles,
                    items: nodes(visible),
                    value: compact ? null : selected,
                    onValueChange: (v) {
                      if (v != null && visible.contains(v)) {
                        setState(() {
                          selected = v;
                          detail = true;
                        });
                      }
                    },
                  ),
                ),
        ),
      ],
    );
  }

  Widget code(String path, bool compact) {
    final compare = widget.comparison && widget.before[path] != widget.after[path];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.small,
      children: [
        if (!compact)
          Row(
            spacing: TRSpacing.small,
            children: [
              Expanded(child: TRText.selectable(path, variant: TRTextVariant.code)),
              if (widget.comparison) status(path),
            ],
          ),
        Expanded(
          child: _Code(
            key: ValueKey(path),
            path: path,
            old: widget.before[path],
            source: widget.after[path],
            compare: compare,
            diff: compare && diff,
            onDiff: (v) => setState(() => diff = v),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final l = context.l10n;
      final size = bounds.biggest;
      final path = selected;
      final close = TRIconButton(
        label: l.windowClose,
        appearance: TRAppearance.ghost,
        icon: const Icon(LucideIcons.x),
        onPressed: () => Navigator.pop(context),
      );
      if (size.width < TRBreakpoints.small || size.height < TRMeasurements.overlayWidthSm) {
        final reading = detail && path != null;
        void back() => setState(() => detail = false);
        return PopScope<void>(
          canPop: !reading,
          onPopInvokedWithResult: (popped, _) {
            if (!popped) back();
          },
          child: TRSurface(
            child: TRSurface.overlay(
              child: Column(
                children: [
                  TRPaneHeader.standard(
                    leading: reading
                        ? TRPaneLeading.icon(
                            icon: LucideIcons.arrowLeft,
                            label: l.commonBack,
                            onPressed: back,
                          )
                        : null,
                    title: TRPaneTitle.text(reading ? path : widget.title),
                    paneActions: [
                      TRPaneAction(
                        icon: LucideIcons.x,
                        label: l.windowClose,
                        iconOnly: true,
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(TRSpacing.medium),
                      child: reading ? code(path, true) : files(true),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      return TRDialog(
        fixedSize: size,
        title: Row(
          children: [
            Expanded(child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
            close,
          ],
        ),
        content: LayoutBuilder(
          builder: (context, box) => SizedBox(
            height: box.minHeight,
            child: TRSplitView(
              insetDivider: true,
              ratio: ratio,
              onRatioChanged: (value) => setState(() => ratio = value),
              minFirstExtent: TRMeasurements.splitPaneMinExtent + TRSpacing.large * 2,
              minSecondExtent: TRMeasurements.overlayWidthSm,
              separatorLabel: l.viewerResize,
              first: files(false),
              second: path == null ? const SizedBox.shrink() : code(path, false),
            ),
          ),
        ),
      );
    },
  );
}

Widget _choice(String first, String second, bool value, ValueChanged<bool> change) => TRToggleGroup(
  value: [value ? 'first' : 'second'],
  onValueChange: (values) {
    if (values.isNotEmpty) change(values.single == 'first');
  },
  children: [
    TRToggle(value: 'first', child: Text(first)),
    TRToggle(value: 'second', child: Text(second)),
  ],
);

typedef CapsuleReviewLine = ({int? old, int? current, String text});
List<String> _lines(String? text) => text == null || text.isEmpty ? [] : text.split('\n');

/// Align equal lines using a bounded LCS. Large rewrites fall back to replacing
/// the differing middle, retaining every line and both original line numbers.
@visibleForTesting
List<CapsuleReviewLine> capsuleReviewDiff(String? before, String? after) {
  final a = _lines(before), b = _lines(after);
  final rows = <CapsuleReviewLine>[];
  int i = 0, j = 0, endA = a.length, endB = b.length;
  void same() {
    rows.add((old: i + 1, current: j + 1, text: a[i]));
    i++;
    j++;
  }

  while (i < endA && j < endB && a[i] == b[j]) {
    same();
  }
  while (endA > i && endB > j && a[endA - 1] == b[endB - 1]) {
    endA--;
    endB--;
  }
  final start = i, width = endB - j + 1, cells = (endA - i + 1) * width;
  if (i < endA && j < endB && cells <= 1000000) {
    final table = Uint32List(cells);
    int at(int x, int y) => (x - start) * width + y - start;
    for (var x = endA - 1; x >= start; x--) {
      for (var y = endB - 1; y >= start; y--) {
        final k = at(x, y), down = table[k + width], right = table[k + 1];
        table[k] = a[x] == b[y]
            ? 1 + table[k + width + 1]
            : down > right
            ? down
            : right;
      }
    }
    while (i < endA && j < endB) {
      if (a[i] == b[j]) {
        same();
      } else if (table[at(i + 1, j)] >= table[at(i, j + 1)]) {
        rows.add((old: i + 1, current: null, text: a[i++]));
      } else {
        rows.add((old: null, current: j + 1, text: b[j++]));
      }
    }
  }
  while (i < endA) {
    rows.add((old: i + 1, current: null, text: a[i++]));
  }
  while (j < endB) {
    rows.add((old: null, current: j + 1, text: b[j++]));
  }
  while (i < a.length) {
    same();
  }
  return rows;
}

class _Code extends StatefulWidget {
  const _Code({
    super.key,
    required this.path,
    required this.old,
    required this.source,
    required this.compare,
    required this.diff,
    required this.onDiff,
  });
  final String path;
  final String? old, source;
  final bool compare, diff;
  final ValueChanged<bool> onDiff;
  @override
  State<_Code> createState() => _CodeState();
}

class _CodeState extends State<_Code> {
  String get source => widget.source ?? widget.old ?? '';
  late final plain = _lines(source);
  late final changes = capsuleReviewDiff(widget.old, widget.source);
  bool wrap = true, search = false;
  String query = '';
  List<int>? matches;
  int get count => widget.diff ? changes.length : plain.length;
  CapsuleReviewLine line(int i) => widget.diff ? changes[i] : (old: i + 1, current: i + 1, text: plain[i]);
  void filter(String text) {
    query = text.toLowerCase();
    matches = query.isEmpty
        ? null
        : [
            for (var i = 0; i < count; i++)
              if (line(i).text.toLowerCase().contains(query)) i,
          ];
  }

  @override
  void didUpdateWidget(_Code oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.diff != oldWidget.diff) filter(query);
  }

  TextSpan highlight(String text, TinyrackThemeData colors) {
    final language = switch (widget.path.split('.').last) {
      'js' || 'mjs' => 'javascript',
      'html' => 'xml',
      'json' => 'json',
      'css' => 'css',
      _ => null,
    };
    if (language != null && text.length < 2048) {
      TextSpan span(syntax.Node node) => TextSpan(
        text: node.value,
        children: node.children?.map(span).toList(),
        style: TextStyle(
          color: switch (node.className) {
            'keyword' || 'type' || 'attr' || 'name' => colors.infoForeground,
            'string' || 'regexp' => colors.successForeground,
            'literal' || 'number' => colors.warningForeground,
            'comment' => colors.textMuted,
            _ => null,
          },
        ),
      );
      try {
        final nodes = syntax.highlight.parse(text, language: language).nodes;
        if (nodes != null) {
          final result = TextSpan(children: nodes.map(span).toList());
          if (result.toPlainText() == text) return result;
        }
      } catch (_) {
        /* Unrecognized fragments remain readable as plain text. */
      }
    }
    return TextSpan(text: text);
  }

  Widget row(BuildContext context, int index) {
    final colors = context.tinyrackTheme;
    final item = line(matches?[index] ?? index);
    final added = item.old == null, removed = item.current == null;
    final digits = count.toString().length;
    String number(int? n) => (n?.toString() ?? '').padLeft(digits);
    final marker = added
        ? '+'
        : removed
        ? '-'
        : ' ';
    final gutter = widget.diff ? '${number(item.old)} ${number(item.current)} $marker' : number(item.current);
    final style = TRTypography.resolve(context, TRTextVariant.code);
    final text = Text.rich(
      highlight(item.text, colors),
      style: style.copyWith(color: colors.text),
      softWrap: wrap,
    );
    return ColoredBox(
      color: added
          ? colors.successSurface
          : removed
          ? colors.dangerSurface
          : colors.surface,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: TRSpacing.medium,
        children: [
          SelectionContainer.disabled(
            child: Text(
              gutter,
              style: style.copyWith(
                color: added
                    ? colors.successForeground
                    : removed
                    ? colors.dangerForeground
                    : colors.textMuted,
              ),
            ),
          ),
          Expanded(
            child: wrap
                ? text
                : SingleChildScrollView(scrollDirection: Axis.horizontal, primary: false, child: text),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final length = matches?.length ?? count;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.small,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          children: [
            if (widget.compare) _choice(l.reviewSourceDiff, l.reviewSourceCode, widget.diff, widget.onDiff),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TRToolbarButton(
                  tooltip: l.viewerSearch,
                  selected: search,
                  onPressed: () => setState(() {
                    search = !search;
                    filter('');
                  }),
                  child: const Icon(LucideIcons.search),
                ),
                TRToolbarButton(
                  tooltip: l.viewerWrap,
                  selected: wrap,
                  onPressed: () => setState(() => wrap = !wrap),
                  child: const Icon(LucideIcons.wrapText),
                ),
                TRCopyButton(
                  value: source,
                  appearance: TRAppearance.ghost,
                  idleLabel: l.commonCopy,
                  copiedLabel: l.chatCopied,
                ),
              ],
            ),
          ],
        ),
        if (search)
          TRTextField(
            autofocus: true,
            placeholder: l.viewerSearch,
            onChanged: (s) => setState(() => filter(s)),
            suffix: matches == null ? null : Text('$length / $count'),
          ),
        Expanded(
          child: length == 0
              ? Center(
                  child: TRText(
                    query.isEmpty ? l.reviewSourceEmpty : l.viewerNoMatch,
                    color: TRTextColor.muted,
                  ),
                )
              : SelectionArea(
                  child: ListView.builder(
                    key: ValueKey((widget.diff, query)),
                    primary: false,
                    itemCount: length,
                    itemBuilder: row,
                  ),
                ),
        ),
      ],
    );
  }
}
