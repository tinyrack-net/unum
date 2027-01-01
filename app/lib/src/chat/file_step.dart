part of 'chat_page.dart';

// Resolve only from the loaded transcript. An ID in arbitrary output is
// never permission to fetch a file, and a draft isn't a published attachment.
extension _FileSteps on _ConversationTranscriptState {
  Widget _details(BuildContext context, _Item item) {
    final raw = _stepDetails(item);
    if (!mounted ||
        item is! _ToolItem ||
        item.ok != true ||
        item.output == null ||
        !const {'file_read', 'file_preview'}.contains(item.name)) {
      return raw;
    }
    final args = item.arguments;
    if (args is! Map || args['id'] is! String) return raw;
    final id = args['id'] as String;
    ChatAttachment? source;
    String? draft;
    void checkDraft(_Item row) {
      if (row is! _ToolItem || row.ok != true || !const {'file_write', 'file_edit'}.contains(row.name)) {
        return;
      }
      if (_fileJson(row.output) case {'id': String key, 'name': String name} when key == id) draft = name;
    }

    for (final row in widget.items) {
      if (row is _UserItem && row != widget.rejected) {
        for (final file in row.files) {
          if (file.id == id) source = file;
        }
      } else if (row is _AttachmentItem && row.file.id == id) {
        source = row.file;
      } else if (row is _ToolSpan) {
        for (final page in row._cache.values) {
          page.rows?.forEach(checkDraft);
        }
      } else {
        checkDraft(row);
      }
    }
    final name = source?.name ?? draft;
    final l = context.l10n;
    final preview = item.name == 'file_preview';
    final result = item.output!;
    final meta = _fileJson(result);
    final media =
        source != null &&
        (source.isImage ||
            source.mime.startsWith('image/') ||
            source.mime.startsWith('audio/') ||
            source.mime == 'application/pdf');
    if (name == null && !preview) return raw;
    final language = languages[name?.split('.').last.toLowerCase()];
    final file = source;
    final text = media
        ? (file?.mime == 'application/pdf' ? (meta?['text']) : null)
        : preview
        ? null
        : result;
    return TRFlowColumn.group(
      children: [
        Row(
          spacing: AppGap.of(context).inline,
          children: [
            Icon(
              media
                  ? LucideIcons.file
                  : language == null
                  ? LucideIcons.fileText
                  : LucideIcons.fileCode,
            ),
            Expanded(child: AppText.label(name ?? id)),
          ],
        ),
        if ((preview || media) && meta?['id'] == id) ...[
          if (meta case {'width': int w, 'height': int h}) AppText.support('$w × $h px'),
          if (meta case {'pages': List pages}) AppText.support('PDF · ${pages.join(', ')}'),
          if (meta case {'start_ms': num start, 'duration_seconds': num seconds})
            AppText.support('${start / 1000}–${start / 1000 + seconds} s'),
          if (preview && meta?['layout'] is Map) AppText.support(l.stepNoScreenshot),
        ],
        if (text is String && text.isNotEmpty)
          TRCodeBlock(
            title: l.scheduleResults,
            code: text,
            language: language,
            highlighter: language != null && text.length <= 4000
                ? codeHighlighter(context.tinyrackTheme)
                : null,
            inset: true,
            wrap: true,
            trailing: CopyIconButton(text: text, label: '${l.commonCopy} · ${l.scheduleResults}'),
          ),
        if (text == '') AppText.support(l.chatNoOutput),
        if (file != null && (media || preview))
          TRFlowColumn.related(
            children: [
              AppText.hintLabel(l.stepSourceFile),
              AttachmentGrid(api, [file]),
            ],
          ),
        TRDisclosureButton(label: Text(l.stepRawData), content: raw),
      ],
    );
  }
}

Map? _fileJson(String? value) {
  if (value == null || value.length > 256 * 1024 || !value.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(value);
    return decoded is Map ? decoded : null;
  } on FormatException {
    return null;
  }
}
