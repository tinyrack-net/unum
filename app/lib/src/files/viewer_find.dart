import '../action_roles.dart';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../widgets.dart' show pageMaxWidth;
import '../text_roles.dart';
import 'file_layout.dart';
import 'text_blocks.dart';

/// The widest match count a find bar reserves, so the field keeps its width
/// while results arrive.
const _countReserve = '10000 / 10000+';

/// Find field, match count and navigation shown over the top of a viewer
/// body. The count keeps its width whether or not there are matches.
class ViewerFindBar extends StatelessWidget {
  const ViewerFindBar({
    required this.changed,
    required this.close,
    required this.select,
    required this.index,
    required this.count,
    this.partial = false,
    this.status,
    super.key,
  });
  final ValueChanged<String> changed;
  final VoidCallback close;
  final ValueChanged<int> select;
  final int index, count;
  final bool partial;

  /// Replaces the count while searching or after an error, e.g. a spinner.
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    void move(int step) {
      if (count > 0) select((index + step) % count);
    }

    final reserve = TRViewerReadout.widthOf(context, _countReserve);
    // The viewer already owns focus when an overlay opens. Give its
    // autofocus field a fresh scope and restore viewer focus on dismissal.
    return FocusScope(
      autofocus: true,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): close,
          const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => move(-1),
        },
        child: LayoutBuilder(
          builder: (context, box) {
            final control = TRControlMetrics.heightOf(TRUiDensityScope.resolveSize(context, null));
            final navigation = [
              TRIconButton(
                appearance: AppAction.auxiliary,
                label: l.viewerPreviousMatch,
                icon: const Icon(LucideIcons.chevronUp),
                onPressed: count == 0 ? null : () => move(-1),
              ),
              TRIconButton(
                appearance: AppAction.auxiliary,
                label: l.viewerNextMatch,
                icon: const Icon(LucideIcons.chevronDown),
                onPressed: count == 0 ? null : () => move(1),
              ),
            ];
            final cancel = TRIconButton(
              appearance: AppAction.cancel,
              label: l.commonCancel,
              icon: const Icon(LucideIcons.x),
              onPressed: close,
            );
            final commands = [...navigation, cancel];
            final compact =
                box.maxWidth < commands.length * (control + TRLayoutGap.toolbar) + TRMeasurements.measureSm;
            final value = count > 0 ? '${index + 1} / $count${partial ? '+' : ''}' : '';
            return Row(
              spacing: TRLayoutGap.toolbar,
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
                Flexible(
                  child: SizedBox(
                    width: reserve,
                    child: LayoutBuilder(
                      builder: (context, constraints) =>
                          status ??
                          (constraints.maxWidth >= reserve
                              ? TRViewerReadout(value, reserve: _countReserve, liveRegion: true)
                              : Semantics(
                                  liveRegion: true,
                                  label: value,
                                  excludeSemantics: true,
                                  child: TRTooltip(
                                    message: value,
                                    child: AppText.hintLabel(
                                      value,
                                      align: TRTextAlign.center,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                )),
                    ),
                  ),
                ),
                if (compact)
                  TRMenu.icon(
                    icon: const Icon(LucideIcons.ellipsis),
                    label: MaterialLocalizations.of(context).moreButtonTooltip,
                    menuChildren: [
                      if (value.isNotEmpty) TRMenuGroupLabel(child: Text(value)),
                      TRMenuItem(
                        onPressed: count == 0 ? null : () => move(-1),
                        child: Text(l.viewerPreviousMatch),
                      ),
                      TRMenuItem(
                        onPressed: count == 0 ? null : () => move(1),
                        child: Text(l.viewerNextMatch),
                      ),
                    ],
                  )
                else
                  ...navigation,
                cancel,
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Literal, case-insensitive matches in a text document.
class DocumentSearch extends ChangeNotifier {
  DocumentSearch(this.blocks);
  final TextBlocks blocks;
  String get source => blocks.source;
  List<int> get starts => blocks.starts;
  static const maxMatches = 10000;
  List<int> matches = const [];
  int index = 0, line = 0, length = 0;

  // First offset at or beyond target in a sorted list.
  static int lowerBound(List<int> offsets, int target) {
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
            ).allMatches(source).take(maxMatches))
              m.start,
          ];
    select(0);
  }

  void select(int target) {
    index = target;
    line = matches.isEmpty ? 0 : lowerBound(starts, matches[index] + 1) - 1;
    notifyListeners();
  }
}

/// [ViewerFindBar] bound to a [DocumentSearch].
class DocumentFindBar extends StatelessWidget {
  const DocumentFindBar({required this.search, required this.close, super.key});
  final DocumentSearch search;
  final VoidCallback close;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: search,
    builder: (context, _) => ViewerFindBar(
      changed: search.find,
      close: close,
      select: search.select,
      index: search.index,
      count: search.matches.length,
      partial: search.matches.length == DocumentSearch.maxMatches,
    ),
  );
}

/// Numbered lines of a document with every match highlighted, starting at
/// the active match. It begins below the find bar shown over it.
class DocumentMatches extends StatefulWidget {
  const DocumentMatches({required this.search, super.key});
  final DocumentSearch search;
  @override
  State<DocumentMatches> createState() => _DocumentMatchesState();
}

class _DocumentMatchesState extends State<DocumentMatches> {
  final scroll = ScrollController(keepScrollOffset: false);
  final active = GlobalKey();
  DocumentSearch get search => widget.search;
  String get source => search.source;

  @override
  void initState() {
    super.initState();
    search.addListener(reveal);
  }

  @override
  void dispose() {
    search.removeListener(reveal);
    scroll.dispose();
    super.dispose();
  }

  void reveal() {
    setState(() {});
    if (scroll.hasClients) scroll.jumpTo(0);
    // The active line starts at offset zero, even with variable-height rows.
    // Reveal the actual hit within wrapped lines, not just the line's start.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || search.matches.isEmpty || !scroll.hasClients) return;
      final paragraph = active.currentContext?.findRenderObject();
      if (paragraph is! RenderParagraph) return;
      final caret = paragraph.getOffsetForCaret(
        TextPosition(offset: search.matches[search.index] - search.starts[search.line]),
        Rect.zero,
      );
      final p = scroll.position;
      scroll.jumpTo((caret.dy - p.viewportDimension / 3).clamp(p.minScrollExtent, p.maxScrollExtent));
    });
  }

  Widget row(BuildContext context, int i) {
    final colors = context.tinyrackTheme;
    final starts = search.starts, matches = search.matches;
    final start = starts[i];
    final end = search.blocks.end(i);
    var pos = start;
    final spans = <TextSpan>[];
    for (
      var j = DocumentSearch.lowerBound(matches, start - search.length + 1);
      j < matches.length && matches[j] < end;
      j++
    ) {
      final hit = matches[j].clamp(start, end);
      if (hit > pos) spans.add(TextSpan(text: source.substring(pos, hit)));
      pos = (matches[j] + search.length).clamp(hit, end);
      spans.add(
        TextSpan(
          text: source.substring(hit, pos),
          style: j == search.index
              ? TextStyle(backgroundColor: colors.primary, color: colors.onPrimary)
              : TextStyle(backgroundColor: colors.warningSurface, color: colors.warningForeground),
        ),
      );
    }
    if (pos < end) spans.add(TextSpan(text: source.substring(pos, end)));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRLayoutGap.group,
      children: [
        AppText.lineNumber('${search.blocks.lines[i]}'),
        Expanded(
          child: RichText(
            key: i == search.line ? active : null,
            text: TextSpan(
              children: spans,
              style: AppText.codeStyle(context).copyWith(color: colors.text),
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
    const center = ValueKey('active-line');
    final line = search.line;
    final top = TRViewerFrame.overlayExtentOf(context);
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: pageMaxWidth),
        child: search.length != 0 && search.matches.isEmpty
            ? Center(child: AppText.secondary(context.l10n.viewerNoMatch))
            : SelectionArea(
                child: CustomScrollView(
                  controller: scroll,
                  center: center,
                  slivers: [
                    SliverPadding(
                      padding: FileDocumentLayout.lineInsets,
                      sliver: SliverList.builder(
                        itemCount: line,
                        itemBuilder: (context, i) => row(context, line - i - 1),
                      ),
                    ),
                    SliverPadding(
                      key: center,
                      padding: FileDocumentLayout.activeLineInsets(top),
                      sliver: SliverList.builder(
                        itemCount: search.starts.length - line,
                        itemBuilder: (context, i) => row(context, line + i),
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

/// Page number entry shown over a paged viewer.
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
    // The viewer already owns focus when an overlay opens. Give its
    // autofocus field a fresh scope and restore viewer focus on dismissal.
    return FocusScope(
      autofocus: true,
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.close},
        child: Row(
          spacing: TRLayoutGap.toolbar,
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
              appearance: AppAction.auxiliary,
              label: l.viewerGoToPage,
              icon: const Icon(LucideIcons.arrowRight),
              onPressed: invalid || page == null ? null : () => widget.go(page!),
            ),
            TRIconButton(
              appearance: AppAction.cancel,
              label: l.commonCancel,
              icon: const Icon(LucideIcons.x),
              onPressed: widget.close,
            ),
          ],
        ),
      ),
    );
  }
}
