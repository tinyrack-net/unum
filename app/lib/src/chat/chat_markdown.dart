import 'package:unum_app/src/l10n/localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../widgets.dart' show secondaryActionSize;

/// Markdown for assistant messages, styled entirely from Tinyrack tokens.
///
/// flutter_markdown_plus still reads the legacy `package:flutter/material`
/// theme. Without a legacy theme in scope it falls back to Material defaults,
/// which paints body text black on the dark surface. The bridge maps the
/// current material_ui theme into the legacy one, and the stylesheet below
/// sets every role explicitly so nothing depends on those defaults.
class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown(this.data, {super.key});

  final String data;

  @override
  Widget build(BuildContext context) {
    // ignore: deprecated_member_use
    return MaterialUiCompatibilityBridge(
      child: Builder(
        builder: (context) => MarkdownBody(
          data: data,
          styleSheet: _styleSheet(context),
          builders: {'pre': _FencedCodeBuilder()},
          onTapLink: (_, href, _) => _open(href),
        ),
      ),
    );
  }

  static Future<void> _open(String? href) async {
    final uri = href == null ? null : Uri.tryParse(href);
    if (uri == null || !const {'http', 'https', 'mailto'}.contains(uri.scheme)) return;
    await launchUrl(uri);
  }

  static MarkdownStyleSheet _styleSheet(BuildContext context) {
    final colors = context.tinyrackTheme;
    TextStyle role(TRTextVariant v) => TRTypography.resolve(context, v).copyWith(color: colors.text);
    final body = role(TRTextVariant.body);
    final strong = body.copyWith(fontWeight: FontWeight.w700);
    return MarkdownStyleSheet(
      p: body,
      pPadding: EdgeInsets.zero,
      a: body.copyWith(color: colors.primaryForeground, decoration: TextDecoration.underline),
      h1: role(TRTextVariant.headingLg),
      h2: role(TRTextVariant.headingMd),
      h3: role(TRTextVariant.headingSm),
      h4: strong,
      h5: strong,
      h6: strong,
      h1Padding: const EdgeInsets.only(top: TRSpacing.small),
      h2Padding: const EdgeInsets.only(top: TRSpacing.small),
      h3Padding: const EdgeInsets.only(top: TRSpacing.extraSmall),
      em: body.copyWith(fontStyle: FontStyle.italic),
      strong: strong,
      del: body.copyWith(decoration: TextDecoration.lineThrough),
      code: role(TRTextVariant.code).copyWith(backgroundColor: colors.surfaceMuted),
      listBullet: body,
      listIndent: TRSpacing.extraLarge,
      blockSpacing: TRSpacing.medium,
      blockquote: body.copyWith(color: colors.textMuted),
      blockquotePadding: const EdgeInsets.symmetric(horizontal: TRSpacing.medium, vertical: TRSpacing.small),
      blockquoteDecoration: BoxDecoration(
        border: Border(left: BorderSide(color: colors.borderStrong, width: 3)),
      ),
      tableHead: strong,
      tableBody: body,
      tableBorder: TableBorder.all(color: colors.border),
      tableCellsPadding: const EdgeInsets.symmetric(horizontal: TRSpacing.medium, vertical: TRSpacing.small),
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

/// Monospace block with a copy button. Long content is capped before layout
/// so a huge command output cannot stall a frame; copy still copies all.
class CodeBlock extends StatelessWidget {
  const CodeBlock({required this.text, this.language, this.maxLines = 30, this.wrap = false, super.key});

  final String text;
  final String? language;
  final int maxLines;

  /// Wrap long lines instead of scrolling. Used for command output, where
  /// a horizontal scroll hides most of the line.
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final capped = text.length > 20000 ? text.substring(0, 20000) : text;
    final lines = capped.split('\n');
    final hidden = lines.length > maxLines ? lines.length - maxLines : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        TRCodeBlock(
          code: hidden > 0 ? lines.take(maxLines).join('\n') : capped,
          language: language,
          wrap: wrap,
          trailing: CopyIconButton(text: text),
        ),
        if (hidden > 0)
          Padding(
            padding: const EdgeInsets.only(top: TRSpacing.extraSmall),
            child: TRText(
              context.l10n.chatMoreLines(hidden.toString()),
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          ),
      ],
    );
  }
}

/// Ghost icon button that copies [text] and briefly shows a check mark.
class CopyIconButton extends StatefulWidget {
  const CopyIconButton({required this.text, this.label, super.key});

  final String text;
  final String? label;

  @override
  State<CopyIconButton> createState() => _CopyIconButtonState();
}

class _CopyIconButtonState extends State<CopyIconButton> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    return TRIconButton(
      appearance: TRAppearance.ghost,
      uiSize: secondaryActionSize(context),
      label: _copied ? context.l10n.chatCopied : widget.label ?? context.l10n.commonCopy,
      icon: Icon(_copied ? LucideIcons.check : LucideIcons.copy),
      onPressed: _copy,
    );
  }
}
