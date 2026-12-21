part of 'asset_documents.dart';

const _extensions = {'md', 'markdown', 'txt', 'json', 'yaml', 'yml', 'toml', 'csv', 'xml'};
String _parent(String path) => path.substring(0, path.lastIndexOf('/') + 1);
String _leaf(String path) => path.split('/').last;
bool _supported(String path) =>
    _leaf(path).contains('.') && _extensions.contains(path.split('.').last.toLowerCase());

extension _SkillFiles on _AssetContentState {
  Widget? treeActions(String path) {
    final changed = draft.changed(path) ? Text('●', semanticsLabel: context.l10n.draftChanged) : null;
    if (!draft.isSkill) return changed;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ?changed,
        TRMenu.icon(
          icon: const Icon(LucideIcons.ellipsis),
          label: '${context.l10n.filesActions} ${label(path)}',
          menuChildren: skillActions(path, tree: true),
        ),
      ],
    );
  }

  TRMenuItem _item(IconData icon, String title, VoidCallback action) =>
      TRMenuItem(leadingIcon: Icon(icon), onPressed: action, child: Text(title));

  Widget treeLabel(String path, String title, {VoidCallback? onTap}) {
    final text = Text(title, overflow: TextOverflow.ellipsis);
    if (!draft.isSkill) return text;
    return TRContextMenu(
      menuChildren: path.endsWith('/') ? folderActions(path) : skillActions(path, tree: true),
      // The row handles pointer taps. The context menu creates a separate
      // accessibility node, so forward its primary action to the same row.
      child: onTap == null ? text : Semantics(button: true, onTap: onTap, child: text),
    );
  }

  Widget folderMenu(String folder) => TRMenu.icon(
    label: '${context.l10n.filesActions} $folder',
    icon: const Icon(LucideIcons.ellipsis),
    menuChildren: folderActions(folder),
  );

  List<TRMenuItem> folderActions(String folder) {
    final l = context.l10n;
    return [
      _item(LucideIcons.filePlus, l.skillsAddFile, () => skillDialog(parent: folder)),
      _item(LucideIcons.folderPlus, l.projectNewFolder, () => skillDialog(folder: true, parent: folder)),
      _item(LucideIcons.upload, l.skillsImportFile, () => importText(folder)),
      _item(LucideIcons.link, l.editorCopyPath, () => _copy(folder)),
      if (draft.emptyFolder(folder.substring(0, folder.length - 1)))
        _item(LucideIcons.trash2, l.skillsDeleteEmpty, () async {
          final yes = await confirmSettingsDanger(
            context,
            title: l.commonDeletePrompt(folder),
            action: l.commonDelete,
          );
          if (mounted && yes) draft.removeEmptyFolder(folder.substring(0, folder.length - 1));
        }),
    ];
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) TRToast.show(context, message: context.l10n.chatCopied, variant: TRStatusVariant.success);
  }

  void _error(String message) => TRToast.show(context, message: message, variant: TRStatusVariant.danger);

  void _withText(String path, void Function(String) use) {
    if (!draft.docs.containsKey(path)) return;
    try {
      use(path.isEmpty && widget.source != null ? widget.source!() : draft.docs[path]!.text);
    } on FormatException {
      _error(context.l10n.skillsBadYaml);
    }
  }

  List<TRMenuItem> skillActions(String path, {bool tree = false}) {
    final l = context.l10n;
    return [
      if (path.isEmpty && widget.editSource != null)
        _item(LucideIcons.filePen, l.skillsRaw, widget.editSource!),
      if (!tree || path.isEmpty) ...[
        _item(
          LucideIcons.folderPlus,
          l.projectNewFolder,
          () => skillDialog(folder: true, parent: _parent(path)),
        ),
        _item(LucideIcons.upload, l.skillsImportFile, () => importText(_parent(path))),
      ],
      if (!draft.fixed.contains(path) && path.isNotEmpty) ...[
        _item(LucideIcons.filePen, l.draftMove, () => skillDialog(path: path, rename: true)),
        _item(LucideIcons.copyPlus, l.commonDuplicate, () => skillDialog(path: path, duplicate: true)),
      ],
      _item(LucideIcons.link, l.editorCopyPath, () => _copy(label(path))),
      _item(LucideIcons.copy, l.editorCopyText, () => _withText(path, _copy)),
      _item(
        LucideIcons.download,
        l.chatDownload,
        () => _withText(
          path,
          (text) => exportFile(context, FileSource.memory(label(_leaf(path)), utf8.encode(text))),
        ),
      ),
      if (!tree && widget.downloadZip != null)
        _item(LucideIcons.archive, l.skillsExportZip, widget.downloadZip!),
      if (!draft.fixed.contains(path) && path.isNotEmpty)
        _item(LucideIcons.trash2, l.skillsRemoveFile, () => remove(path)),
    ];
  }

  Future<void> importText(String parent) async {
    final message = context.l10n.skillsTextOnly;
    try {
      final file = await openFile();
      if (file == null || !mounted) return;
      if (!_supported(file.name) || await file.length() > 256 * 1024) throw const FormatException();
      final bytes = await file.readAsBytes();
      final text = utf8.decode(bytes);
      if (bytes.length > 256 * 1024 || RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]').hasMatch(text)) {
        throw const FormatException();
      }
      if (mounted) await skillDialog(parent: parent, imported: (name: _leaf(file.name), text: text));
    } on Exception {
      if (mounted) _error(message);
    }
  }

  Future<void> skillDialog({
    String path = '',
    String? parent,
    bool rename = false,
    bool duplicate = false,
    bool folder = false,
    ({String name, String text})? imported,
  }) async {
    final l = context.l10n;
    if (folder && draft.directories.length >= 64) return _error(l.skillsFolderLimit);
    if (!folder && !rename && draft.docs.length > 64) return _error(l.skillsLimit);
    final directories = {'', ...draft.folders};
    var location = parent ?? _parent(path);
    String file = imported?.name ?? (rename || duplicate ? _leaf(path) : '');
    if (duplicate) {
      final dot = file.lastIndexOf('.');
      final stem = dot < 0 ? file : file.substring(0, dot);
      final ext = dot < 0 ? '' : file.substring(dot);
      var n = 2;
      do {
        file = '$stem-$n$ext';
        n++;
      } while (draft.docs.containsKey('$location$file'));
    }
    String? error;
    final title = folder
        ? l.projectNewFolder
        : imported != null
        ? l.skillsImportFile
        : duplicate
        ? l.commonDuplicate
        : rename
        ? l.draftMove
        : l.skillsAddFile;
    final result = await showTRDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          void submit() {
            final name = file.trim();
            if (folder) {
              final target = '$location$name';
              if (name.isEmpty || name.contains('/') || name.contains('\\') || name == '.' || name == '..') {
                update(() => error = l.skillsFolderInvalid);
              } else if (directories.contains('$target/') || draft.docs.containsKey(target)) {
                update(() => error = l.projectExists);
              } else if (!draft.valid(target, rename: false)) {
                update(() => error = l.draftPathError);
              } else {
                Navigator.pop(c, target);
              }
              return;
            }
            final target = '$location$name${_leaf(name).contains('.') ? '' : '.md'}';
            if (name.isEmpty ||
                _leaf(name).isEmpty ||
                name.startsWith('/') ||
                target == path ||
                !draft.valid(target, rename: rename, from: path)) {
              update(() => error = l.draftPathError);
            } else if (!_supported(target)) {
              update(() => error = l.skillsTextOnly);
            } else {
              Navigator.pop(c, target);
            }
          }

          return TRDialog(
            title: Text(title),
            content: TRSettingsForm(
              children: [
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(c),
                  label: l.projectFolder,
                  value: location,
                  items: [
                    for (final dir in directories.toList()..sort())
                      TRSelectItem(value: dir, label: dir.isEmpty ? l.skillsRoot : dir),
                  ],
                  onValueChange: (v) {
                    if (v != null) {
                      update(() {
                        location = v;
                        error = null;
                      });
                    }
                  },
                ),
                TRTextField(
                  label: folder ? l.projectFolderName : l.skillsFileName,
                  initialValue: file,
                  autofocus: true,
                  placeholder: folder ? 'references' : 'guide.md',
                  helperText: folder
                      ? null
                      : rename
                      ? l.skillsLinksHint
                      : l.skillsExtHint,
                  errorText: error,
                  onChanged: (v) {
                    file = v;
                    if (error != null) update(() => error = null);
                  },
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            actions: Wrap(
              alignment: WrapAlignment.end,
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.small,
              children: [
                TRButton(
                  appearance: TRAppearance.ghost,
                  onPressed: () => Navigator.pop(c),
                  child: Text(l.commonCancel),
                ),
                TRButton(
                  intent: TRIntent.primary,
                  onPressed: submit,
                  child: Text(
                    folder
                        ? l.skillsCreateFolder
                        : rename
                        ? l.commonSave
                        : duplicate
                        ? l.commonDuplicate
                        : l.skillsAddFile,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (!mounted || result == null || !draft.docs.containsKey(path)) return;
    if (folder) {
      if (!draft.createFolder(result)) _error(l.draftPathError);
      return;
    }
    draft.put(
      result,
      rename: rename,
      from: path,
      content: imported?.text ?? (duplicate ? draft.docs[path]!.text : ''),
    );
  }
}
