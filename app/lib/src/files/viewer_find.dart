import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../widgets.dart' show pageMaxWidth;

class ViewerFindBar extends StatelessWidget {
  const ViewerFindBar({
    required this.changed,
    required this.close,
    required this.select,
    required this.index,
    required this.count,
    this.partial = false,
    super.key,
  });
  final ValueChanged<String> changed;
  final VoidCallback close;
  final ValueChanged<int> select;
  final int index, count;
  final bool partial;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    void move(int step) {
      if (count > 0) select((index + step) % count);
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): close,
        const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => move(-1),
      },
      child: Row(
        children: [
          Expanded(
            child: TRTextField(
              autofocus: true,
              placeholder: l.viewerSearch,
              onChanged: changed,
              textInputAction: TextInputAction.search,
              onEditingComplete: () {},
              onSubmitted: (_) => move(1),
            ),
          ),
          if (count > 0)
            Padding(
              padding: const EdgeInsets.only(left: TRSpacing.small),
              child: Semantics(
                liveRegion: true,
                child: TRText('${index + 1} / $count${partial ? '+' : ''}', variant: TRTextVariant.label),
              ),
            ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.viewerPreviousMatch,
            icon: const Icon(LucideIcons.chevronUp),
            onPressed: count == 0 ? null : () => move(-1),
          ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.viewerNextMatch,
            icon: const Icon(LucideIcons.chevronDown),
            onPressed: count == 0 ? null : () => move(1),
          ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.commonCancel,
            icon: const Icon(LucideIcons.x),
            onPressed: close,
          ),
        ],
      ),
    );
  }
}

class DocumentFind extends StatefulWidget {
  const DocumentFind({required this.source, required this.close, required this.truncated, super.key});
  final String source;
  final VoidCallback close;
  final bool truncated;
  @override
  State<DocumentFind> createState() => _DocumentFindState();
}

class _DocumentFindState extends State<DocumentFind> {
  final scroll = ScrollController(keepScrollOffset: false);
  final active = GlobalKey();
  String get source => widget.source;
  late final starts = [0, for (final newline in '\n'.allMatches(source)) newline.end];
  List<int> matches = const [];
  int index = 0, line = 0, length = 0;

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  // First offset at or beyond target in a sorted list.
  int lowerBound(List<int> offsets, int target) {
    var lo = 0, hi = offsets.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (offsets[mid] < target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void find(String query) {
    length = query.length;
    matches = query.isEmpty
        ? const []
        : [
            for (final m in RegExp(
              RegExp.escape(query),
              caseSensitive: false,
              unicode: true,
            ).allMatches(source))
              m.start,
          ];
    select(0);
  }

  void select(int target) {
    setState(() {
      index = target;
      line = matches.isEmpty ? 0 : lowerBound(starts, matches[index] + 1) - 1;
    });
    if (scroll.hasClients) scroll.jumpTo(0);
    // The active line starts at offset zero, even with variable-height rows.
    // Reveal the actual hit within wrapped lines, not just the line's start.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || matches.isEmpty || !scroll.hasClients) return;
      final paragraph = active.currentContext?.findRenderObject();
      if (paragraph is! RenderParagraph) return;
      final caret = paragraph.getOffsetForCaret(
        TextPosition(offset: matches[index] - starts[line]),
        Rect.zero,
      );
      final p = scroll.position;
      scroll.jumpTo((caret.dy - p.viewportDimension / 3).clamp(p.minScrollExtent, p.maxScrollExtent));
    });
  }

  Widget row(BuildContext context, int i) {
    final colors = context.tinyrackTheme;
    final start = starts[i];
    final end = i + 1 == starts.length ? source.length : starts[i + 1] - 1;
    var pos = start;
    final spans = <TextSpan>[];
    for (var j = lowerBound(matches, start); j < matches.length && matches[j] < end; j++) {
      final hit = matches[j];
      if (hit > pos) spans.add(TextSpan(text: source.substring(pos, hit)));
      pos = hit + length;
      spans.add(
        TextSpan(
          text: source.substring(hit, pos),
          style: j == index
              ? TextStyle(backgroundColor: colors.primary, color: colors.onPrimary)
              : TextStyle(backgroundColor: colors.warningSurface, color: colors.warningForeground),
        ),
      );
    }
    if (pos < end) spans.add(TextSpan(text: source.substring(pos, end)));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRSpacing.medium,
      children: [
        TRText('${i + 1}', color: TRTextColor.muted, variant: TRTextVariant.code),
        Expanded(
          child: RichText(
            key: i == line ? active : null,
            text: TextSpan(
              children: spans,
              style: TRTypography.resolve(context, TRTextVariant.code).copyWith(color: colors.text),
            ),
            textScaler: MediaQuery.textScalerOf(context),
            selectionRegistrar: SelectionContainer.maybeOf(context),
            selectionColor: DefaultSelectionStyle.of(context).selectionColor ?? colors.surfaceSelected,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    const center = ValueKey('active-line');
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: pageMaxWidth),
        child: Padding(
          padding: const EdgeInsets.all(TRSpacing.large),
          child: Column(
            spacing: TRSpacing.medium,
            children: [
              ViewerFindBar(
                changed: find,
                close: widget.close,
                select: select,
                index: index,
                count: matches.length,
              ),
              if (widget.truncated)
                TRText(l.viewerLarge, color: TRTextColor.muted, variant: TRTextVariant.bodySm),
              Expanded(
                child: length != 0 && matches.isEmpty
                    ? Center(child: TRText(l.viewerNoMatch, color: TRTextColor.muted))
                    : SelectionArea(
                        child: CustomScrollView(
                          controller: scroll,
                          center: center,
                          slivers: [
                            SliverList.builder(
                              itemCount: line,
                              itemBuilder: (context, i) => row(context, line - i - 1),
                            ),
                            SliverList.builder(
                              key: center,
                              itemCount: starts.length - line,
                              itemBuilder: (context, i) => row(context, line + i),
                            ),
                          ],
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ViewerPageField extends StatefulWidget {
  const ViewerPageField({required this.count, required this.go, required this.close, super.key});
  final int count;
  final ValueChanged<int> go;
  final VoidCallback close;
  @override
  State<ViewerPageField> createState() => _ViewerPageFieldState();
}

class _ViewerPageFieldState extends State<ViewerPageField> {
  int? page;
  bool invalid = false;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.close},
      child: Row(
        children: [
          Expanded(
            child: TRTextField(
              autofocus: true,
              placeholder: l.viewerGoToPage,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.go,
              invalid: invalid,
              suffix: Text('/ ${widget.count}'),
              onChanged: (text) => setState(() {
                page = int.tryParse(text, radix: 10);
                invalid = text.isNotEmpty && (page == null || page! < 1 || page! > widget.count);
              }),
              onEditingComplete: () {},
              onSubmitted: (_) {
                if (!invalid && page != null) widget.go(page!);
              },
            ),
          ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.viewerGoToPage,
            icon: const Icon(LucideIcons.arrowRight),
            onPressed: invalid || page == null ? null : () => widget.go(page!),
          ),
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: l.commonCancel,
            icon: const Icon(LucideIcons.x),
            onPressed: widget.close,
          ),
        ],
      ),
    );
  }
}
