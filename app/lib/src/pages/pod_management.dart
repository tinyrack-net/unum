part of 'capsules_page.dart';

// Management belongs to the collection: reading source and refreshing after a
// write must never take the detail route, which can run the native handler.
mixin _PodManagement on State<CapsulesSettings>, SettingsAsyncAction<CapsulesSettings> {
  List<PodSummary>? pods;

  Widget options(PodSummary item) {
    final l = context.l10n;
    return TRMenu.icon(
      label: l.commonOptions(item.title),
      icon: const Icon(LucideIcons.ellipsis),
      enabled: !busy,
      menuChildren: [
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.pencil),
          onPressed: () => namePod(item),
          child: Text(l.homeRename),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.copyPlus),
          onPressed: () => namePod(item, duplicate: true),
          child: Text(l.capsuleDuplicate),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.history),
          onPressed: () => history(item),
          child: Text(l.capsuleHistory),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.download),
          onPressed: widget.session.isDemo ? null : () => exportSource(item),
          child: Text(l.capsuleExport),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.trash2),
          onPressed: () => deletePod(item),
          child: Text(l.commonDelete),
        ),
      ],
    );
  }

  // Data writes can advance generation without changing the reviewed source.
  // Resolve it before asking, never between confirmation and the write.
  Future<void> review(PodSummary selected, Future<void> Function(PodSummary) show) => run(() async {
    final library = await widget.session.queries.fresh(Queries.capsuleLibrary);
    if (!mounted) return;
    pods = library;
    final current = _matchingRevision(library, selected);
    if (current == null) {
      error = context.l10n.capsuleChanged;
      return;
    }
    await show(current);
  });

  Future<void> mutate(Future<void> Function(CoreApi api) write) async {
    final api = widget.session.api;
    try {
      await write(api);
    } on ApiException catch (e) {
      if (e.status != 409) rethrow;
      if (mounted) error = context.l10n.capsuleChanged;
      // A stale action must be reviewed again, never replayed.
    }
    if (mounted) pods = await widget.session.queries.fresh(Queries.capsuleLibrary);
  }

  Future<void> namePod(PodSummary selected, {bool duplicate = false}) => review(selected, (item) async {
    final l = context.l10n;
    var name = item.title;
    final title = await showTRDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          final valid =
              name.trim().isNotEmpty &&
              name.trim().runes.length <= 100 &&
              (duplicate || name.trim() != item.title);
          void submit() {
            if (valid) Navigator.pop(c, name.trim());
          }

          return TRDialog(
            title: Text(duplicate ? l.capsuleDuplicate : l.capsuleRename),
            content: TRSettingsForm(
              children: [
                if (duplicate && item.hasBrowser) TRText(l.capsuleBrowserWarning),
                TRTextField(
                  label: l.commonName,
                  autofocus: true,
                  initialValue: item.title,
                  onChanged: (v) => update(() => name = v),
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            actions: _actions(
              c,
              l.commonCancel,
              TRButton(
                intent: TRIntent.primary,
                onPressed: valid ? submit : null,
                child: Text(duplicate ? l.commonDuplicate : l.homeRename),
              ),
            ),
          );
        },
      ),
    );
    if (title != null && mounted) {
      await mutate((api) async {
        await api.managePod(item, duplicate ? 'duplicate' : 'rename', title: title);
      });
    }
  });

  Future<void> deletePod(PodSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: l.commonDeletePrompt(item.title),
      description: l.capsuleDeleteWarning,
      action: l.commonDelete,
    );
    if (ok && mounted) {
      await mutate((api) async {
        await api.managePod(item, 'delete');
      });
    }
  });

  Future<void> history(PodSummary selected) => review(selected, (item) async {
    final session = widget.session;
    final restore = await showTRDialog<_Restore>(
      context: context,
      builder: (_) => _SourceHistory(session: session, item: item),
    );
    if (!mounted) return;
    if (restore == null) {
      pods = await session.queries.fresh(Queries.capsuleLibrary);
    } else {
      await mutate((api) async {
        await api.managePod(restore.item, 'restore', sourceRevision: restore.revision);
      });
    }
  });

  Future<void> exportSource(PodSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    final source = await widget.session.api.podSource(item.id, item.revision);
    if (!mounted) return;
    if (source.id != item.id || source.revision != item.revision) {
      error = l.capsuleChanged;
      return;
    }
    final ok = await confirmSettingsDanger(
      context,
      title: l.capsuleExport,
      description: l.capsuleExportWarning,
      action: l.capsuleExport,
    );
    if (!ok || !mounted) return;
    final id = item.id.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
    await exportFile(
      context,
      FileSource('capsule-$id.json', () async => utf8.encode(source.exportJson()), mime: 'application/json'),
    );
  });

  Future<void> importSource() => run(() async {
    final l = context.l10n;
    final file = await widget.pickSource();
    if (file == null || !mounted) return;
    // Read once: the file can be replaced while the consent dialog is open.
    const limit = 2 * 1024 * 1024;
    final length = await file.length();
    if (length <= 0 || length > limit) {
      error = l.capsuleInvalidFile;
      return;
    }
    final String source;
    final ({String title, int tools}) preview;
    try {
      final bytes = await file.readAsBytes();
      if (bytes.length != length) throw const FormatException();
      source = utf8.decode(bytes);
      preview = _previewImport(source);
    } on FormatException {
      error = l.capsuleInvalidFile;
      return;
    }
    if (!mounted) return;
    final ok = await confirmSettingsDanger(
      context,
      title: l.capsuleImportPrompt(preview.title),
      description: [
        if (preview.tools > 0) l.capsuleImportTools(preview.tools),
        l.capsuleImportWarning,
      ].join('\n\n'),
      action: l.capsuleImport,
    );
    if (!ok || !mounted) return;
    final api = widget.session.api;
    await api.importPod(source);
    if (mounted) pods = await widget.session.queries.fresh(Queries.capsuleLibrary);
  });
}

typedef _Restore = ({PodSummary item, int revision});

PodSummary? _matchingRevision(List<PodSummary> library, PodSummary selected) => library
    .where((p) => p.id == selected.id && p.revision == selected.revision && p.hasView == selected.hasView)
    .firstOrNull;

// Only inspect the envelope and declared tools. The server validates the project.
({String title, int tools}) _previewImport(String source) {
  final data = jsonDecode(source);
  if (data is! Map ||
      data.length != 3 ||
      !const {'unum-capsule-v1', 'unum-pod-v1'}.contains(data['format'])) {
    throw const FormatException();
  }
  final title = data['title'];
  if (title is! String ||
      title.trim().isEmpty ||
      title.runes.length > 100 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(title)) {
    throw const FormatException();
  }
  if (data['code'] case String code) {
    if (code.trim().isEmpty) throw const FormatException();
    return (title: title, tools: 0);
  }
  final files = data['files'];
  if (files is! Map ||
      files.values.any((v) => v is! String) ||
      files['server.js'] is! String ||
      (files['server.js'] as String).trim().isEmpty) {
    throw const FormatException();
  }
  if (files['capsule.json'] case String manifest) {
    if (jsonDecode(manifest) case {'tools': Map tools}) return (title: title, tools: tools.length);
    throw const FormatException();
  }
  return (title: title, tools: 0);
}

Future<XFile?> _pickPodSource() => openFile(
  acceptedTypeGroups: const [
    XTypeGroup(
      label: 'JSON',
      extensions: ['json'],
      mimeTypes: ['application/json'],
      uniformTypeIdentifiers: ['public.json'],
    ),
  ],
);

Widget _actions(BuildContext context, String dismiss, Widget? primary) => Wrap(
  alignment: WrapAlignment.end,
  spacing: TRSpacing.small,
  runSpacing: TRSpacing.small,
  children: [
    TRButton(appearance: TRAppearance.ghost, onPressed: () => Navigator.pop(context), child: Text(dismiss)),
    ?primary,
  ],
);

class _SourceHistory extends StatefulWidget {
  const _SourceHistory({required this.session, required this.item});
  final AppSession session;
  final PodSummary item;
  @override
  State<_SourceHistory> createState() => _SourceHistoryState();
}

class _SourceHistoryState extends State<_SourceHistory> with SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<PodVersion>? versions;
  late int revision = widget.item.revision;
  PodSource? source;
  bool stale = false;
  String? path;

  @override
  void initState() {
    super.initState();
    load(revision);
  }

  Future<void> load(int selection) => run(() async {
    revision = selection;
    source = null;
    final api = widget.session.api;
    final item = widget.item;
    final history = versions ?? await api.podHistory(item.id);
    if (!mounted) return;
    if (history.firstOrNull?.revision != item.revision) {
      stale = true;
      error = context.l10n.capsuleChanged;
      return;
    }
    versions = history;
    final data = await api.podSource(item.id, selection);
    if (!mounted) return;
    if (data.id != item.id || data.revision != selection) {
      stale = true;
      error = context.l10n.capsuleChanged;
      return;
    }
    source = data;
    path = data.files.containsKey('server.js') ? 'server.js' : data.files.keys.firstOrNull;
  });

  Future<void> restore() => run(() async {
    final library = await widget.session.queries.fresh(Queries.capsuleLibrary);
    if (!mounted) return;
    final current = _matchingRevision(library, widget.item);
    if (current == null) {
      stale = true;
      error = context.l10n.capsuleChanged;
      return;
    }
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: l.capsuleRestorePrompt(revision),
      description: l.capsuleRestoreWarning,
      action: l.capsuleRestore,
    );
    if (ok && mounted) Navigator.pop<_Restore>(context, (item: current, revision: revision));
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final current = widget.item.revision;
    final data = source;
    return TRDialog(
      title: Text(l.capsuleHistory),
      content: TRSettingsForm(
        children: [
          if (versions case final history?)
            TRSelect<int>.controlled(
              presentation: TRSelectPresentation.adaptive(context),
              label: l.capsuleVersion,
              value: revision,
              enabled: !busy && !stale,
              items: [
                for (final v in history)
                  TRSelectItem(
                    value: v.revision,
                    label: [
                      '#${v.revision}',
                      if (v.revision == current) l.capsuleCurrent,
                      v.title,
                    ].join(' · '),
                  ),
              ],
              onValueChange: (v) {
                if (v != null && v != revision) load(v);
              },
            ),
          if (error case final message?) ...[
            TRText(message),
            if (!stale) TRButton(onPressed: () => load(revision), child: Text(l.commonTryAgain)),
          ] else if (data == null)
            const LoadingRegion(child: LoadingField(lines: 4))
          else ...[
            if (data.files.isNotEmpty)
              TRSelect<String>.controlled(
                presentation: TRSelectPresentation.adaptive(context),
                label: l.sourceFiles,
                value: path,
                items: [for (final name in data.files.keys) TRSelectItem(value: name, label: name)],
                onValueChange: (v) {
                  if (v != null) setState(() => path = v);
                },
              ),
            TRCodeBlock(code: data.files[path] ?? data.code ?? '', wrap: true),
          ],
        ],
      ),
      actions: _actions(
        context,
        l.windowClose,
        !stale && data != null && revision != current
            ? TRButton(onPressed: busy ? null : restore, child: Text(l.capsuleRestore))
            : null,
      ),
    );
  }
}
