import 'package:highlight/highlight.dart' as syntax;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

TRCodeHighlighter codeHighlighter(TinyrackThemeData colors) => (request) async {
  final nodes = syntax.highlight.parse(request.code, language: request.language).nodes;
  if (nodes == null) return null;
  TextSpan span(syntax.Node n) => TextSpan(
    text: n.value,
    children: n.children?.map(span).toList(),
    style: TextStyle(
      color: switch (n.className) {
        'keyword' || 'type' || 'attr' => colors.infoForeground,
        'deletion' => colors.dangerForeground,
        'string' || 'regexp' || 'addition' => colors.successForeground,
        'number' || 'literal' => colors.warningForeground,
        'comment' => colors.textMuted,
        _ => null,
      },
    ),
  );
  return TRCodeHighlightResult(span: TextSpan(children: nodes.map(span).toList()));
};
