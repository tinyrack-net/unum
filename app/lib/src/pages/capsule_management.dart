part of 'capsules_page.dart';

// Reading source and refreshing management data never launch a capsule.
mixin _CapsuleManagement on State<CapsulesSettings>, SettingsAsyncAction<CapsulesSettings> {
  Future<void> refreshLibrary();
  Future<void> accessSaved();

  Widget options(CapsuleSummary item, {VoidCallback? onOpen, VoidCallback? onClose}) {
    final l = context.l10n;
    // On compact web, the menu sheet must consume its synthetic history
    // entry before GoRouter writes the destination URL.
    void navigate(String path, {CapsuleLaunch? launch}) {
      afterOverlayPop(Navigator.of(context, rootNavigator: true), () {
        if (mounted) context.go(path, extra: launch);
      });
    }

    return TRMenu.icon(
      label: l.commonOptions(item.title),
      icon: const Icon(LucideIcons.ellipsis),
      enabled: !busy,
      onOpen: onOpen,
      onClose: onClose,
      menuChildren: [
        if (item.hasView)
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.settings),
            onPressed: () => navigate(Routes.capsuleManage(item.id)),
            child: Text(l.capsuleManage),
          ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.pencil),
          onPressed: () => editInfo(item),
          child: Text(l.capsuleEditInfo),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.keyRound),
          onPressed: () => editAccess(item, accountsOnly: true),
          child: Text(l.capsuleAccounts),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.shield),
          onPressed: () => editAccess(item),
          child: Text(l.capsulePermissions),
        ),
        if (!item.hasView)
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.blocks),
            onPressed: () => navigate(Routes.capsule(item.id), launch: CapsuleLaunch(item.id, item.revision)),
            child: Text(l.capsuleOpen),
          )
        else ...[
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.code),
            onPressed: () => history(item, currentOnly: true),
            child: Text(l.capsuleSourceCode),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.history),
            onPressed: () => history(item),
            child: Text(l.capsuleHistory),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.copyPlus),
            onPressed: () => duplicateCapsule(item),
            child: Text(l.capsuleDuplicate),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.download),
            onPressed: widget.session.isDemo ? null : () => exportSource(item),
            child: Text(l.capsuleExport),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.trash2),
            onPressed: () => deleteCapsule(item),
            child: Text(l.commonDelete),
          ),
        ],
      ],
    );
  }

  // Check the selected source before asking, never between confirmation and the write.
  Future<void> review(CapsuleSummary selected, Future<void> Function(CapsuleSummary) show) => run(() async {
    final current = await _matchingRevision(widget.session, selected);
    if (!mounted) return;
    if (current == null) {
      error = context.l10n.capsuleChanged;
      await refreshLibrary();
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
    if (mounted) await refreshLibrary();
  }

  Future<void> editAccess(CapsuleSummary selected, {bool accountsOnly = false}) =>
      review(selected, (item) async {
        final api = widget.session.api;
        final access = await api.capsuleAccess(item.id);
        if (!mounted) return;
        if (access.sourceRevision == null) {
          error = context.l10n.capsuleAccessUpdateRequired;
          return;
        }
        if (access.sourceRevision != item.revision) {
          error = context.l10n.capsuleChanged;
          await refreshLibrary();
          return;
        }
        final queries = widget.session.queries;
        final secrets = access.credentials.isEmpty ? <SecretInfo>[] : await queries.fresh(Queries.secrets);
        final envs = accountsOnly || access.environments.isEmpty
            ? <EnvInfo>[]
            : await queries.fresh(Queries.envs);
        final profiles = accountsOnly || access.profiles.isEmpty
            ? <BrowserProfile>[]
            : await api.browserProfiles();
        if (!mounted) return;
        final save = await showCapsuleAccessEditor(
          context,
          widget.session,
          item,
          access,
          secrets,
          envs,
          profiles,
          accountsOnly: accountsOnly,
        );
        if (!mounted || save == null) return;
        if (save || widget.name != null) await accessSaved();
        if (mounted) await refreshLibrary();
      });

  Future<void> editInfo(CapsuleSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    var name = item.title, description = item.description, icon = item.icon, color = item.color;
    final save = await showAdaptiveEditor<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          final title = name.trim();
          final text = description.trim();
          final appearanceChanged = icon != item.icon || color != item.color;
          final valid =
              _validTitle(title) &&
              _validDescription(text) &&
              (title != item.title || text != item.description || appearanceChanged);
          return AppEditor(
            changed: name != item.title || description != item.description || appearanceChanged,
            title: Text(l.capsuleEditInfo),
            content: TRSettingsForm(
              children: [
                TRNavigationRow.staticContent(
                  leading: capsuleMark(c, icon, color, item.id),
                  label: Text(
                    title.isEmpty ? l.commonPreview : title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  description: text.isEmpty ? null : Text(text, maxLines: 2, overflow: TextOverflow.ellipsis),
                ),
                TRTextField(
                  inlineValue: true,
                  label: l.commonName,
                  initialValue: item.title,
                  invalid: !_validTitle(title),
                  onChanged: (v) => update(() => name = v),
                ),
                TRTextField(
                  label: l.capsuleDescription,
                  initialValue: item.description,
                  helperText: '${text.runes.length}/120',
                  invalid: !_validDescription(text),
                  onChanged: (v) => update(() => description = v),
                ),
                _AppearancePicker(
                  id: item.id,
                  icon: icon,
                  color: color,
                  onIcon: (v) => update(() => icon = v),
                  onColor: (v) => update(() => color = v),
                ),
              ],
            ),
            primaryAction: TRButton(
              intent: AppAction.commit,
              onPressed: valid ? () => Navigator.pop(c, true) : null,
              child: Text(l.commonSave),
            ),
          );
        },
      ),
    );
    if (save == true && mounted) {
      await mutate((api) async {
        await api.updateCapsuleMetadata(
          item,
          title: name.trim(),
          description: description.trim(),
          icon: icon,
          color: color,
        );
      });
    }
  });

  Future<void> duplicateCapsule(CapsuleSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    var name = item.title;
    final title = await showAdaptiveEditor<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          final valid = _validTitle(name.trim());
          void submit() {
            if (valid) Navigator.pop(c, name.trim());
          }

          return AppEditor(
            changed: name != item.title,
            title: Text(l.capsuleDuplicate),
            content: TRSettingsForm(
              children: [
                if (item.hasBrowser) TRText(l.reviewNewBrowser),
                TRTextField(
                  inlineValue: true,
                  label: l.commonName,
                  autofocus: true,
                  initialValue: item.title,
                  onChanged: (v) => update(() => name = v),
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            primaryAction: TRButton(
              intent: AppAction.commit,
              onPressed: valid ? submit : null,
              child: Text(l.commonDuplicate),
            ),
          );
        },
      ),
    );
    if (title != null && mounted) {
      await mutate((api) async {
        await api.manageCapsule(item, 'duplicate', title: title);
      });
    }
  });

  Future<void> deleteCapsule(CapsuleSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: l.commonDeletePrompt(item.title),
      description: l.capsuleDeleteWarning,
      action: l.commonDelete,
    );
    if (ok && mounted) {
      await mutate((api) async {
        await api.manageCapsule(item, 'delete');
        if (mounted && widget.name != null) context.pop();
      });
    }
  });

  Future<void> history(CapsuleSummary selected, {bool currentOnly = false}) => review(selected, (item) async {
    final session = widget.session;
    final restore = await showTRDialog<_Restore>(
      context: context,
      builder: (_) => _SourceHistory(session: session, item: item, currentOnly: currentOnly),
    );
    if (!mounted || currentOnly) return;
    if (restore == null) {
      await refreshLibrary();
    } else {
      await mutate((api) async {
        await api.manageCapsule(restore.item, 'restore', sourceRevision: restore.revision);
      });
    }
  });

  Future<void> exportSource(CapsuleSummary selected) => review(selected, (item) async {
    final l = context.l10n;
    final source = await widget.session.api.capsuleSource(item.id, item.revision);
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
    await api.importCapsule(source);
    if (mounted) await refreshLibrary();
  });
}

typedef _Restore = ({CapsuleSummary item, int revision});

Future<CapsuleSummary?> _matchingRevision(AppSession session, CapsuleSummary selected) async {
  final current = await session.queries.fresh(session.queries.capsule(selected.id));
  if (current == null || current.revision != selected.revision || current.hasView != selected.hasView) {
    return null;
  }
  return current;
}

final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
bool _validTitle(String title) =>
    title.trim().isNotEmpty && title.runes.length <= 100 && !_control.hasMatch(title);
bool _validDescription(String text) => text.runes.length <= 120 && !_control.hasMatch(text);

// Only inspect the envelope and declared tools. The server validates the project.
({String title, int tools}) _previewImport(String source) {
  final data = jsonDecode(source);
  if (data is! Map ||
      data.keys.any(
        (key) => !const {'format', 'title', 'description', 'icon', 'color', 'code', 'files'}.contains(key),
      ) ||
      data.containsKey('code') == data.containsKey('files') ||
      data['format'] != 'unum-capsule-v1') {
    throw const FormatException();
  }
  final title = data['title'];
  if (title is! String || !_validTitle(title)) throw const FormatException();
  for (final key in ['description', 'icon', 'color']) {
    if (!data.containsKey(key)) continue;
    final value = data[key];
    if (value is! String ||
        (key == 'description' && !_validDescription(value)) ||
        (key == 'icon' && value.isNotEmpty && !capsuleIcons.contains(value)) ||
        (key == 'color' && value.isNotEmpty && !capsuleColors.contains(value))) {
      throw const FormatException();
    }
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

Future<XFile?> _pickCapsuleSource() => openFile(
  acceptedTypeGroups: const [
    XTypeGroup(
      label: 'JSON',
      extensions: ['json'],
      mimeTypes: ['application/json'],
      uniformTypeIdentifiers: ['public.json'],
    ),
  ],
);

class _SourceHistory extends StatefulWidget {
  const _SourceHistory({required this.session, required this.item, required this.currentOnly});
  final bool currentOnly;
  final AppSession session;
  final CapsuleSummary item;
  @override
  State<_SourceHistory> createState() => _SourceHistoryState();
}

class _SourceHistoryState extends State<_SourceHistory> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<CapsuleVersion>? versions;
  late int revision = widget.item.revision;
  CapsuleSource? source;
  CapsuleSource? baseline;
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
    if (!widget.currentOnly) {
      final history = versions ?? await api.capsuleHistory(item.id);
      if (!mounted) return;
      if (history.firstOrNull?.revision != item.revision) {
        stale = true;
        error = context.l10n.capsuleChanged;
        return;
      }
      versions = history;
    }
    final data = await api.capsuleSource(item.id, selection);
    if (!mounted) return;
    if (data.id != item.id || data.revision != selection) {
      stale = true;
      error = context.l10n.capsuleChanged;
      return;
    }
    source = data;
    if (selection == item.revision) baseline = data;
    path = data.files.containsKey('server.js') ? 'server.js' : data.files.keys.firstOrNull;
  });

  Future<void> restore() => run(() async {
    final current = await _matchingRevision(widget.session, widget.item);
    if (!mounted) return;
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
      title: Text(widget.currentOnly ? l.capsuleSourceCode : l.capsuleHistory),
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
            if (!stale)
              TRNavigationRow(
                disclosure: false,
                onPressed: () => load(revision),
                label: Text(l.commonTryAgain),
              ),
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
            TRNavigationRow(
              disclosure: false,
              onPressed: () {
                Map<String, String> files(CapsuleSource value) =>
                    value.code == null ? value.files : {'view.js': value.code!};
                final compare = revision != current && baseline != null;
                showCapsuleSourceReview(
                  context,
                  title: '${widget.item.title} · ${compare ? '#$current → ' : ''}#$revision',
                  before: compare ? files(baseline!) : const {},
                  after: files(data),
                  comparison: compare,
                );
              },
              label: Text(
                revision != current && baseline != null ? l.reviewSourceCompare : l.reviewSourceOpen,
              ),
            ),
            TRCodeBlock(code: data.files[path] ?? data.code ?? '', wrap: true),
          ],
        ],
      ),
      actions: TRActionGroup(
        alignment: WrapAlignment.end,
        children: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => Navigator.pop(context),
            child: Text(l.windowClose),
          ),
          if (!widget.currentOnly && !stale && data != null && revision != current)
            TRButton(onPressed: busy ? null : restore, child: Text(l.capsuleRestore)),
        ],
      ),
    );
  }
}

class _AppearancePicker extends StatefulWidget {
  const _AppearancePicker({
    required this.id,
    required this.icon,
    required this.color,
    required this.onIcon,
    required this.onColor,
  });
  final String id, icon, color;
  final ValueChanged<String> onIcon, onColor;
  @override
  State<_AppearancePicker> createState() => _AppearancePickerState();
}

class _AppearancePickerState extends State<_AppearancePicker> {
  String? search;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final query = search?.trim().toLowerCase() ?? '';
    final keys = capsuleIcons.where(
      (k) => k.contains(query) || l.capsuleIconLabel(k).toLowerCase().contains(query),
    );
    Widget choice(String key, {required bool palette}) {
      final selected = key == (palette ? widget.color : widget.icon);
      final style = AppAction.choice(selected, navigation: true);
      final tint = capsuleColor(context, key, widget.id);
      return Semantics(
        selected: selected,
        child: TRIconButton(
          key: ValueKey('capsule-${palette ? 'color' : 'icon'}:$key'),
          label: key.isEmpty
              ? '${palette ? l.capsuleColor : l.capsuleIcon} · ${l.capsuleAutomatic}'
              : palette
              ? l.capsuleColorLabel(key)
              : l.capsuleIconLabel(key),
          intent: palette ? AppAction.swatch : style.intent,
          appearance: style.appearance,
          icon: key.isEmpty
              ? const Icon(LucideIcons.sparkles)
              : !palette
              ? Icon(capsuleIcon(key))
              : SizedBox.square(
                  dimension: ProductLayout.capsuleGlyph(large: true),
                  child: DecoratedBox(
                    decoration: BoxDecoration(color: tint, shape: BoxShape.circle),
                    child: selected ? Icon(LucideIcons.check, color: context.tinyrackTheme.surface) : null,
                  ),
                ),
          onPressed: () {
            FocusScope.of(context).unfocus();
            if (palette) {
              widget.onColor(key);
            } else {
              widget.onIcon(key);
              if (search != null) setState(() => search = null);
            }
          },
        ),
      );
    }

    Widget grid(Iterable<String> values, {required bool palette}) => LayoutBuilder(
      builder: (context, box) {
        final entries = values.toList();
        final capacity = box.maxWidth ~/ ProductLayout.capsuleMark(large: false);
        final columns = capacity >= 8 ? 8 : 4;
        return Column(
          spacing: AppGap.of(context).caption,
          children: [
            for (var i = 0; i < entries.length; i += columns)
              Row(
                children: [
                  for (var j = i; j < i + columns; j++)
                    Expanded(
                      child: Center(child: j < entries.length ? choice(entries[j], palette: palette) : null),
                    ),
                ],
              ),
          ],
        );
      },
    );
    return TRFlowColumn.group(
      children: [
        TRFlowColumn.related(
          children: [
            Row(
              children: [
                Expanded(child: AppText.label('${l.capsuleColor} · ${l.capsuleColorLabel(widget.color)}')),
                choice('', palette: true),
              ],
            ),
            grid(capsuleColors, palette: true),
          ],
        ),
        TRFlowColumn.related(
          children: [
            if (search == null)
              Row(
                children: [
                  Expanded(child: AppText.label('${l.capsuleIcon} · ${l.capsuleIconLabel(widget.icon)}')),
                  choice('', palette: false),
                  TRIconButton(
                    appearance: AppAction.auxiliary,
                    label: l.capsuleSearchIcons,
                    icon: const Icon(LucideIcons.search),
                    onPressed: () => setState(() => search = ''),
                  ),
                ],
              )
            else
              TRTextField(
                autofocus: true,
                leadingIcon: LucideIcons.search,
                placeholder: l.capsuleSearchIcons,
                onChanged: (v) => setState(() => search = v),
                trailingAction: TRFieldAction(
                  icon: LucideIcons.x,
                  label: l.commonCancel,
                  onPressed: () => setState(() => search = null),
                ),
              ),
            if (keys.isEmpty) AppText.support(l.capsuleNoResults) else grid(keys, palette: false),
          ],
        ),
      ],
    );
  }
}
