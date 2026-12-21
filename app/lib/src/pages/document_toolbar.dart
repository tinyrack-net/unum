part of 'asset_documents.dart';

class _DocumentHeader extends StatelessWidget {
  const _DocumentHeader({
    required this.draft,
    required this.split,
    required this.choose,
    required this.add,
    required this.move,
    required this.duplicate,
    required this.remove,
    required this.toggle,
    required this.extra,
    required this.alongside,
    required this.onSplit,
  });
  final AssetDocuments draft;
  final bool split;
  final VoidCallback choose, add, move, duplicate, remove;
  final VoidCallback? toggle, onSplit;
  final List<TRMenuItem> extra;
  final bool alongside;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final path = draft.selected;
    final name = path.isEmpty ? 'SKILL.md' : path.split('/').last;
    final locked = draft.locked.contains(path);
    final preview = draft.preview;
    final changed = draft.changed(path);
    final picker = !split && draft.showFiles;
    final editablePath = draft.allowFiles && !draft.fixed.contains(path) && !locked;
    Future<void> copy(String value) async {
      await Clipboard.setData(ClipboardData(text: value));
      if (context.mounted) {
        TRToast.show(context, message: l.chatCopied, variant: TRStatusVariant.success);
      }
    }

    TRMenuItem item(IconData icon, String label, VoidCallback press) =>
        TRMenuItem(leadingIcon: Icon(icon), onPressed: press, child: Text(label));
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= TRBreakpoints.compact;
        final menu = TRMenu.icon(
          icon: const Icon(LucideIcons.ellipsis),
          label: l.filesActions,
          menuChildren: [
            if (draft.allowFiles && !split) item(LucideIcons.filePlus, l.skillsAddFile, add),
            ...extra,
            if (!wide && onSplit != null)
              item(
                LucideIcons.columns2,
                alongside ? l.commonEdit : l.skillsSplit,
                alongside ? () => draft.setSplit(false) : onSplit!,
              ),
            if (!draft.isSkill && path.isNotEmpty) item(LucideIcons.link, l.editorCopyPath, () => copy(path)),
            if (!draft.isSkill) item(LucideIcons.copy, l.editorCopyText, () => copy(draft._current.text)),
            if (!draft.isSkill && editablePath) ...[
              item(LucideIcons.filePen, l.draftMove, move),
              item(LucideIcons.copyPlus, l.commonDuplicate, duplicate),
              item(LucideIcons.trash2, l.skillsRemoveFile, remove),
            ],
          ],
        );
        return TRDocumentToolbar(
          title: Row(
            spacing: TRSpacing.extraSmall,
            children: [
              Expanded(
                child: Row(
                  spacing: TRSpacing.small,
                  children: [
                    if (picker)
                      Flexible(
                        child: TRButton(
                          appearance: TRAppearance.ghost,
                          leading: Icon(locked ? LucideIcons.lockKeyhole : LucideIcons.folderTree),
                          onPressed: choose,
                          child: Text(name, overflow: TextOverflow.ellipsis, maxLines: 1),
                        ),
                      )
                    else ...[
                      Icon(
                        locked
                            ? LucideIcons.lockKeyhole
                            : path.isEmpty
                            ? LucideIcons.bookOpen
                            : path.endsWith('.js')
                            ? LucideIcons.fileCode
                            : LucideIcons.fileText,
                        size: TRControlMetrics.iconSizeOf(TRUiSize.md),
                      ),
                      if (wide && path.contains('/'))
                        Flexible(
                          child: TRText.inherit(
                            '${path.substring(0, path.lastIndexOf('/')).split('/').join('  ›  ')}  ›',
                            color: TRTextColor.muted,
                            truncate: true,
                          ),
                        ),
                      Flexible(
                        flex: 2,
                        child: TRText.inherit(name, weight: TRTextWeight.medium, truncate: true),
                      ),
                    ],
                    if (changed) Text('●', semanticsLabel: l.draftChanged),
                    if (wide && locked)
                      Flexible(
                        child: TRText(
                          l.draftReadOnly,
                          variant: TRTextVariant.caption,
                          color: TRTextColor.muted,
                          truncate: true,
                        ),
                      ),
                  ],
                ),
              ),
              if (toggle != null)
                if (wide)
                  TRToggleGroup(
                    value: [
                      alongside
                          ? 'split'
                          : preview
                          ? 'preview'
                          : 'edit',
                    ],
                    onValueChange: (values) {
                      if (values.isEmpty) return;
                      if (values.first == 'split') {
                        onSplit?.call();
                      } else if (values.first == 'edit' && alongside) {
                        draft.setSplit(false);
                      } else if ((values.first == 'preview') != preview) {
                        toggle!();
                      }
                    },
                    children: [
                      TRToggle(value: 'edit', child: Text(l.commonEdit)),
                      TRToggle(value: 'preview', child: Text(l.commonPreview)),
                      if (onSplit != null) TRToggle(value: 'split', child: Text(l.skillsSplit)),
                    ],
                  )
                else
                  TRIconButton(
                    appearance: TRAppearance.ghost,
                    label: preview ? l.commonEdit : l.commonPreview,
                    icon: Icon(preview ? LucideIcons.pencil : LucideIcons.eye),
                    onPressed: toggle,
                  ),
              if (locked)
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  label: l.commonSearch,
                  icon: const Icon(LucideIcons.search),
                  onPressed: draft._current.find.findMode,
                ),
              menu,
            ],
          ),
        );
      },
    );
  }
}

class _DocumentSource extends StatelessWidget {
  const _DocumentSource({
    required this.draft,
    required this.ext,
    required this.locked,
    required this.markdown,
    required this.toggleWrap,
    required this.search,
    required this.child,
    super.key,
  });
  final AssetDocuments draft;
  final String ext;
  final bool locked, markdown;
  final VoidCallback toggleWrap;
  final Widget? search;
  final Widget child;

  Future<void> reference(BuildContext context, _Document d) async {
    final path = draft.selected;
    final selected = d.code.selection;
    final paths = draft.docs.keys.where((p) => p.isNotEmpty && p != path).toList()..sort();
    var query = '';
    final result = await showTRDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => TRDialog(
          title: Text(ctx.l10n.editorReference),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.small,
            children: [
              TRTextField(
                placeholder: ctx.l10n.commonSearch,
                textInputAction: TextInputAction.search,
                onChanged: (s) => update(() => query = s.toLowerCase()),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final p in paths.where((p) => p.toLowerCase().contains(query)))
                        TRButton(
                          appearance: TRAppearance.ghost,
                          leading: const Icon(LucideIcons.fileText),
                          onPressed: () => Navigator.pop(ctx, p),
                          child: Text(p, overflow: TextOverflow.ellipsis),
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
    if (!context.mounted || draft.selected != path) return;
    d.code.selection = selected;
    if (result != null) {
      d.code.insertLink(
        target: documentReference(path, result),
        label: result.split('/').last.replaceAll(']', r'\]').replaceAll('[', r'\['),
      );
    }
    d.focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final d = draft._current;
    final c = d.code;
    final touch = TRUiDensityScope.of(context) == TRUiDensity.comfortable;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final l = context.l10n;
    final js = ext == 'js' || ext == 'mjs';
    final language = markdown
        ? 'Markdown'
        : js
        ? 'JavaScript'
        : ext.toUpperCase();
    void run(VoidCallback command, [CodeLineSelection? restore]) {
      if (c.isComposing) return;
      if (restore != null) c.selection = restore;
      command();
      d.focus.requestFocus();
      c.makeCursorVisible();
    }

    Widget tools() => ListenableBuilder(
      listenable: d.edits,
      builder: (context, _) {
        Widget button(
          IconData icon,
          String label,
          VoidCallback? command, {
          bool active = false,
          String? shortcut,
          bool focus = true,
        }) {
          final press = command == null
              ? null
              : focus
              ? () => run(command)
              : command;
          if (touch) {
            return TRIconButton(
              label: label,
              appearance: active ? TRAppearance.outline : TRAppearance.ghost,
              icon: Icon(icon),
              onPressed: press,
            );
          }
          final mod = Theme.of(context).platform == TargetPlatform.macOS ? '⌘' : 'Ctrl+';
          return TRToolbarButton(
            tooltip: shortcut == null ? label : '$label ($mod$shortcut)',
            selected: active,
            onPressed: press,
            child: Icon(icon, semanticLabel: label, size: TRControlMetrics.iconSizeOf(TRUiSize.md)),
          );
        }

        Widget mark(IconData icon, String title, String marker, [String? key]) =>
            button(icon, title, () => c.surround(marker), active: c.surrounded(marker), shortcut: key);
        final headings = RegExp(r'^#{1,6} ');
        final lists = RegExp(r'^(?:[-*+] (?:\[[ xX]\] )?|\d+\. )');
        return CodeEditorTapRegion(
          child: TRToolbar(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  primary: false,
                  child: Row(
                    spacing: TRSpacing.extraSmall,
                    children: [
                      TRToolbarGroup(
                        children: [
                          button(LucideIcons.undo2, l.editorUndo, c.canUndo ? c.undo : null, shortcut: 'Z'),
                          button(
                            LucideIcons.redo2,
                            l.editorRedo,
                            c.canRedo ? c.redo : null,
                            shortcut: 'Shift+Z',
                          ),
                        ],
                      ),
                      const TRToolbarSeparator(),
                      if (markdown) ...[
                        TRToolbarGroup(
                          children: [
                            TRMenu.icon(
                              icon: const Icon(LucideIcons.heading),
                              uiSize: touch ? TRUiSize.xl : TRUiSize.md,
                              label: l.editorHeading,
                              onOpen: () {
                                d.headingSelection = c.selection;
                                d.headingOpen.value = true;
                              },
                              onClose: () => d.headingOpen.value = false,
                              menuChildren: [
                                for (var i = 0; i <= 4; i++)
                                  TRMenuItem(
                                    onPressed: () => run(
                                      () => c.prefixLines(i == 0 ? '' : '${'#' * i} ', replace: headings),
                                      d.headingSelection,
                                    ),
                                    child: Text(i == 0 ? l.editorBody : '${l.editorHeading} $i'),
                                  ),
                              ],
                            ),
                            mark(LucideIcons.bold, l.editorBold, '**', 'B'),
                            mark(LucideIcons.italic, l.editorItalic, '*', 'I'),
                            mark(LucideIcons.strikethrough, l.editorStrike, '~~'),
                          ],
                        ),
                        const TRToolbarSeparator(),
                        TRToolbarGroup(
                          children: [
                            button(LucideIcons.list, l.editorList, () => c.prefixLines('- ', replace: lists)),
                            button(
                              LucideIcons.listOrdered,
                              l.editorOrdered,
                              () => c.prefixLines('1. ', numbered: true, replace: lists),
                            ),
                            button(
                              LucideIcons.listChecks,
                              l.editorChecklist,
                              () => c.prefixLines('- [ ] ', replace: lists),
                            ),
                          ],
                        ),
                        const TRToolbarSeparator(),
                        TRToolbarGroup(
                          children: [
                            button(LucideIcons.link, l.editorLink, c.insertLink, shortcut: 'K'),
                            if (draft.docs.keys.any((p) => p.isNotEmpty && p != draft.selected))
                              button(
                                LucideIcons.fileSymlink,
                                l.editorReference,
                                () => reference(context, d),
                                focus: false,
                              ),
                            mark(LucideIcons.code, l.editorInline, '`'),
                            button(LucideIcons.squareCode, l.editorBlock, c.fencedBlock),
                            button(LucideIcons.quote, l.editorQuote, () => c.prefixLines('> ')),
                            button(LucideIcons.minus, l.editorRule, () => c.replaceSelection('\n\n---\n\n')),
                          ],
                        ),
                      ] else
                        TRToolbarGroup(
                          children: [
                            button(LucideIcons.indentDecrease, l.editorOutdent, c.applyOutdent),
                            button(LucideIcons.indentIncrease, l.editorIndent, c.indentLines),
                            if (js)
                              button(
                                LucideIcons.messageSquareCode,
                                l.editorComment,
                                () => c.prefixLines('// '),
                              ),
                            button(LucideIcons.wrapText, l.viewerWrap, toggleWrap, active: d.wrap),
                            if (js && touch)
                              for (final s in ['{', '}', '[', ']', '(', ')', ';', '=', '/', '`'])
                                TRButton(
                                  appearance: TRAppearance.ghost,
                                  onPressed: () => run(() => c.replaceSelection(s)),
                                  child: Text(s),
                                ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
              const TRToolbarSeparator(),
              button(LucideIcons.search, l.commonSearch, d.find.findMode, shortcut: 'F', focus: false),
            ],
          ),
        );
      },
    );
    final field = CallbackShortcuts(
      bindings: {
        for (final meta in [true, false]) ...{
          SingleActivator(LogicalKeyboardKey.keyF, meta: meta, control: !meta): d.find.findMode,
          if (markdown && !locked) ...{
            SingleActivator(LogicalKeyboardKey.keyB, meta: meta, control: !meta): () =>
                run(() => c.surround('**')),
            SingleActivator(LogicalKeyboardKey.keyI, meta: meta, control: !meta): () =>
                run(() => c.surround('*')),
            SingleActivator(LogicalKeyboardKey.keyK, meta: meta, control: !meta): () => run(c.insertLink),
          },
        },
      },
      child: child,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxHeight < TRMeasurements.overlayWidthSm;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            if (!locked && !touch && (!compact || search == null)) tools(),
            ?search,
            Expanded(child: field),
            if (!locked && touch && search == null && (!compact || keyboard))
              ListenableBuilder(
                listenable: Listenable.merge([d.focus, d.headingOpen]),
                builder: (context, _) =>
                    d.focus.hasFocus || d.headingOpen.value ? tools() : const SizedBox.shrink(),
              ),
            if (!touch && !compact)
              ListenableBuilder(
                listenable: d.edits,
                builder: (context, _) => Row(
                  children: [
                    Expanded(
                      child: TRText(
                        language,
                        variant: TRTextVariant.caption,
                        color: TRTextColor.muted,
                        truncate: true,
                      ),
                    ),
                    TRText(
                      l.editorCursor(c.selection.extentIndex + 1, c.selection.extentOffset + 1),
                      variant: TRTextVariant.caption,
                      color: TRTextColor.muted,
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}
