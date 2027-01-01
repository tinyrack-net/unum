import '../product_layout.dart' show AppGap;
import '../action_roles.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../control_sizes.dart';
import '../copy_feedback.dart';
import 'chat_layout.dart';
import 'reply_fade.dart';

export '../copy_feedback.dart' show copyWithFeedback;

/// Markdown for assistant messages, styled entirely from Tinyrack tokens.
///
/// flutter_markdown_plus still reads the legacy `package:flutter/material`
/// theme. Without a legacy theme in scope it falls back to Material defaults,
/// which paints body text black on the dark surface. The bridge maps the
/// current material_ui theme into the legacy one, and the stylesheet below
/// sets every role explicitly so nothing depends on those defaults.
class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown(
    this.data, {
    this.localOnly = false,
    this.transcript = false,
    this.muted = false,
    this.onRelativeLink,
    super.key,
  });
  final ValueChanged<String>? onRelativeLink;
  final bool localOnly;
  final bool transcript;

  /// Secondary text, such as model reasoning beside its answer.
  final bool muted;

  final String data;

  @override
  Widget build(BuildContext context) {
    // ignore: deprecated_member_use
    return MaterialUiCompatibilityBridge(
      child: Builder(
        builder: (context) => _ChatMarkdownBody(
          transcript: transcript,
          data: data,
          imageBuilder: localOnly ? (_, _, alt) => Text(alt ?? '') : null,
          styleSheet: _styleSheet(context),
          builders: {'pre': _FencedCodeBuilder()},
          onTapLink: (_, href, _) {
            if (href != null && onRelativeLink != null && Uri.tryParse(href)?.hasScheme == false) {
              onRelativeLink!(href);
            } else {
              _open(href);
            }
          },
        ),
      ),
    );
  }

  static Future<void> _open(String? href) async {
    final uri = href == null ? null : Uri.tryParse(href);
    if (uri == null || !const {'http', 'https', 'mailto'}.contains(uri.scheme)) return;
    await launchUrl(uri);
  }

  MarkdownStyleSheet _styleSheet(BuildContext context) {
    final colors = context.tinyrackTheme;
    final scale = TRChatTypography.bodyOf(context).fontSize! / TRChatTypography.body.fontSize!;
    TextStyle role(TRTextVariant v, TextStyle reading) {
      final style = !transcript
          ? TRTypography.resolve(context, v)
          : v == TRTextVariant.code
          ? TRChatTypography.codeOf(context)
          : reading.copyWith(fontSize: reading.fontSize! * scale);
      return style.copyWith(color: muted ? colors.textMuted : colors.text);
    }

    final compact =
        TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact;
    final body = role(TRTextVariant.body, TRChatTypography.body);
    final strong = body.copyWith(fontWeight: TRTypography.bold);
    return MarkdownStyleSheet(
      p: body,
      pPadding: EdgeInsets.zero,
      a: body.copyWith(color: colors.primaryForeground, decoration: TextDecoration.underline),
      h1: role(TRTextVariant.headingLg, TRChatTypography.h1),
      h2: role(TRTextVariant.headingMd, TRChatTypography.h2),
      h3: role(TRTextVariant.headingSm, TRChatTypography.h3),
      h4: strong,
      h5: strong,
      h6: strong,
      // Transcript blocks already get the reading gap, including across
      // streamed chunks. A leading heading must start on the message edge.
      h1Padding: transcript ? EdgeInsets.zero : EdgeInsets.only(top: AppGap.of(context).heading),
      h2Padding: transcript ? EdgeInsets.zero : EdgeInsets.only(top: AppGap.of(context).heading),
      h3Padding: transcript ? EdgeInsets.zero : EdgeInsets.only(top: AppGap.of(context).caption),
      em: body.copyWith(fontStyle: FontStyle.italic),
      strong: strong,
      del: body.copyWith(decoration: TextDecoration.lineThrough),
      // Flutter paints selection behind the span background.
      code: role(
        TRTextVariant.code,
        TRChatTypography.code,
      ).copyWith(backgroundColor: colors.text.withValues(alpha: 0.08)),
      listBullet: body,
      listIndent: transcript ? TRChatTypography.listIndent : ChatLayout.listIndent(compact: compact),
      blockSpacing: transcript ? TRChatTypography.blockSpacing : AppGap.of(context).inline,
      blockquote: body.copyWith(color: colors.textMuted),
      blockquotePadding: ChatLayout.quoteInsets,
      blockquoteDecoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: colors.borderStrong, width: TRControlMetrics.accentWidth),
        ),
      ),
      tableHead: strong,
      tableBody: body,
      tableBorder: TableBorder.all(color: colors.border),
      tableCellsPadding: ChatLayout.tableCellInsets(compact: compact),
      tableHeadCellsDecoration: BoxDecoration(color: colors.surfaceMuted),
      // Columns share the message width and cell text wraps, so a table never
      // overflows the column or hides a column behind a scrollbar.
      tableColumnWidth: const FlexColumnWidth(),
      tablePadding: EdgeInsets.zero,
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.border)),
      ),
      // Fenced blocks are drawn by [_FencedCodeBuilder].
      codeblockPadding: EdgeInsets.zero,
      codeblockDecoration: const BoxDecoration(),
    );
  }
}

// flutter_markdown_plus 1.1 uses blockSpacing even between sibling <li>
// rows. Keep its parsed widgets (including recognizers and numbering), but
// omit those spacers in chat only. Paragraphs inside loose items keep theirs.
class _ChatMarkdownBody extends MarkdownBody {
  const _ChatMarkdownBody({
    required this.transcript,
    required super.data,
    required super.imageBuilder,
    required super.styleSheet,
    required super.builders,
    required super.onTapLink,
  });

  final bool transcript;

  @override
  Widget build(BuildContext context, List<Widget>? children) {
    if (!transcript) return super.build(context, children);
    // Keep the first paragraph mounted when the second arrives. MarkdownBody
    // normally replaces its single child with a Column at that point.
    final body = context.dependOnInheritedWidgetOfExactType<ReplyFade>() == null
        ? super.build(context, children)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children ?? const [],
          );
    return _transcript(context, body);
  }

  // The renderer groups list rows in a Column. Descend through item bodies
  // and block quotes too, without changing indentation or inline content.
  Widget _transcript(BuildContext context, Widget widget) => switch (widget) {
    Wrap(:final children) => Wrap(
      crossAxisAlignment: widget.crossAxisAlignment,
      alignment: widget.alignment,
      children: [for (final child in children) child is Text ? ReplyFade.paragraph(context, child) : child],
    ),
    Column(:final children) => Column(
      mainAxisSize: widget.mainAxisSize,
      crossAxisAlignment: widget.crossAxisAlignment,
      children: [
        for (var i = 0; i < children.length; i++)
          if (!_betweenItems(children, i)) _transcript(context, children[i]),
      ],
    ),
    Row() => Row(
      mainAxisSize: widget.mainAxisSize,
      crossAxisAlignment: widget.crossAxisAlignment,
      textBaseline: widget.textBaseline,
      children: widget.children.map((child) => _transcript(context, child)).toList(),
    ),
    Flexible() => Flexible(fit: widget.fit, flex: widget.flex, child: _transcript(context, widget.child)),
    DecoratedBox(child: final child?) => DecoratedBox(
      decoration: widget.decoration,
      child: _transcript(context, child),
    ),
    Padding(child: final child?) => Padding(padding: widget.padding, child: _transcript(context, child)),
    _ => widget,
  };

  bool _betweenItems(List<Widget> children, int i) =>
      i > 0 &&
      i + 1 < children.length &&
      children[i] is SizedBox &&
      _listRow(children[i - 1]) &&
      _listRow(children[i + 1]);

  bool _listRow(Widget widget) => switch (widget) {
    Row(children: [SizedBox(child: Widget()), Flexible()]) => true,
    _ => false,
  };
}

class _FencedCodeBuilder extends MarkdownElementBuilder {
  static final _language = RegExp(r'\blanguage-(\S+)');

  @override
  bool isBlockElement() => true;

  @override
  Widget visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final fence = element.children?.whereType<md.Element>().firstOrNull;
    final classes = fence?.attributes['class'];
    return CodeBlock(
      text: element.textContent.replaceFirst(RegExp(r'\n$'), ''),
      language: classes == null ? null : _language.firstMatch(classes)?.group(1),
      // Chat replies are read, not edited: wrapping keeps every line visible
      // on narrow screens instead of hiding it behind a horizontal scroll.
      wrap: true,
    );
  }
}

/// Full code with a copy action. The page owns vertical scrolling.
class CodeBlock extends StatelessWidget {
  const CodeBlock({required this.text, this.language, this.copyLabel, this.wrap = false, super.key});

  final String text;
  final String? language;
  final String? copyLabel;
  final bool wrap;

  @override
  Widget build(BuildContext context) => TRCodeBlock(
    code: text,
    language: language,
    wrap: wrap,
    footer: Align(
      alignment: AlignmentDirectional.centerEnd,
      child: CopyIconButton(text: text, label: copyLabel),
    ),
  );
}

/// Ghost icon button that copies [text] and briefly shows a check mark.
class CopyIconButton extends StatefulWidget implements TRGhostIconSlot {
  const CopyIconButton({required this.text, this.label, super.key});

  final String text;
  final String? label;

  @override
  TRUiSize ghostIconSize(BuildContext context) => UnumSize.secondary(context);

  @override
  State<CopyIconButton> createState() => _CopyIconButtonState();
}

class _CopyIconButtonState extends State<CopyIconButton> with CopyFeedback<CopyIconButton> {
  @override
  String copyIdentity(CopyIconButton widget) => widget.text;

  @override
  Widget build(BuildContext context) {
    return TRIconButton(
      appearance: AppAction.auxiliary,
      uiSize: widget.ghostIconSize(context),
      label: copied ? context.l10n.chatCopied : widget.label ?? context.l10n.commonCopy,
      icon: Icon(copied ? LucideIcons.check : LucideIcons.copy),
      onPressed: () => copyText(widget.text),
    );
  }
}
