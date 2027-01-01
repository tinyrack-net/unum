import '../ui_policy.dart';
import '../action_roles.dart';
import '../widgets.dart' show ErrorAlert;
import '../command_lane.dart';

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../chat/chat_markdown.dart';
import '../editor.dart';
import '../files/actions.dart';
import '../files/source.dart';
import '../product_layout.dart';
import '../settings_framework.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'document_commands.dart';

part 'document_toolbar.dart';
part 'skill_files.dart';

/// The empty path is the skill body, never a file or serialized front matter.
class AssetDocuments extends ChangeNotifier {
  AssetDocuments(
    Map<String, String> files, {
    required this.selected,
    this.fixed = const {},
    this.locked = const {},
    this.allowFiles = true,
    Iterable<String> directories = const [],
  }) {
    for (final entry in files.entries) {
      docs[entry.key] = _Document(entry.value, preview: entry.value.isNotEmpty);
    }
    saved = Map.of(files);
    _directories.addAll(directories);
    _savedDirectories = Set.of(_directories);
    treeController = TRTreeNavController<String>(expanded: [for (final dir in folders) 'dir:$dir']);
  }
  // Explicit directories survive even when their last file is removed. File
  // paths also imply parents in skills imported without directory records.
  final _directories = <String>{};
  late Set<String> _savedDirectories;
  late final TRTreeNavController<String> treeController;
  List<String> get directories => _directories.toList()..sort();
  Set<String> get folders => _foldersOf(docs.keys, _directories);
  static Set<String> _foldersOf(Iterable<String> files, Iterable<String> directories) => {
    for (final path in [...files, for (final dir in directories) '$dir/'])
      for (final slash in '/'.allMatches(path)) path.substring(0, slash.end),
  };
  void _reveal(String path) {
    for (final slash in '/'.allMatches(path)) {
      treeController.setExpanded('dir:${path.substring(0, slash.end)}', true);
    }
  }

  bool createFolder(String path) {
    if (!isSkill || !allowFiles || _directories.length >= 64 || !valid(path, rename: false)) return false;
    _directories.add(path);
    _reveal('$path/');
    notifyListeners();
    return true;
  }

  bool emptyFolder(String path) =>
      _directories.contains(path) &&
      !docs.keys.any((key) => key.startsWith('$path/')) &&
      !_directories.any((dir) => dir.startsWith('$path/'));
  void removeEmptyFolder(String path) {
    if (!allowFiles || !emptyFolder(path)) return;
    _directories.remove(path);
    _retainParent(path);
    treeController.setExpanded('dir:$path/', false);
    notifyListeners();
  }

  final Set<String> fixed, locked;
  final bool allowFiles;
  bool get isSkill => docs.containsKey('');
  bool get showFiles => isSkill || docs.length > 1;
  bool _skillPreview = false;
  bool _sideBySide = false;
  double previewRatio = .5;
  void setSplit(bool value) {
    _sideBySide = value;
    _skillPreview = false;
    notifyListeners();
  }

  void replaceBody(String body) {
    if (isSkill) replaceText('', body);
  }

  void replaceText(String path, String body) {
    final old = docs[path]!;
    if (old.text == body) return;
    docs[path] = _Document(body, preview: false);
    docs[path]!.wasChanged = changed(path);
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    notifyListeners();
  }

  bool get preview => isSkill ? _skillPreview : _current.preview;
  void togglePreview() {
    if (isSkill) {
      _sideBySide = false;
      _skillPreview = !_skillPreview;
    } else {
      _current.preview = !_current.preview;
    }
    notifyListeners();
  }

  final docs = <String, _Document>{};
  late Map<String, String> saved;
  String selected;
  double ratio = .31;
  void _edited(_Document document) {
    if (document != _current) return;
    final changedNow = changed(selected);
    if (document.wasChanged == changedNow) return;
    document.wasChanged = changedNow;
    notifyListeners();
  }

  _Document get _current => docs[selected]!;
  Map<String, String> get files => {for (final e in docs.entries) e.key: e.value.text};
  bool changed(String path) => saved[path] != docs[path]?.text;
  String get body => docs['']!.text;
  // Compare the visible tree. Moving a file away and back can record its
  // parent explicitly without changing anything the owner would save.
  bool get dirty {
    if (saved.length != docs.length || docs.keys.any(changed)) return true;
    final before = _foldersOf(saved.keys, _savedDirectories);
    final now = folders;
    return before.length != now.length || !before.containsAll(now);
  }

  void markSaved(Map<String, String> snapshot, {List<String>? directories}) {
    _savedDirectories = Set.of(directories ?? _directories);
    saved = snapshot;
    for (final e in docs.entries) {
      e.value.wasChanged = changed(e.key);
    }
    notifyListeners();
  }

  void select(String path) {
    selected = path;
    _reveal(path);
    notifyListeners();
  }

  bool valid(String path, {required bool rename, String? from}) {
    if (isSkill && (utf8.encode(path).length > 1024 || RegExp(r'[:\x00-\x1f\x7f-\x9f]').hasMatch(path))) {
      return false;
    }
    if (path.isEmpty ||
        path.contains('\\') ||
        path.split('/').any((s) => s.isEmpty || s == '.' || s == '..')) {
      return false;
    }
    if (docs.containsKey('') && path.split('/').first.toLowerCase() == 'skill.md') return false;
    if (isSkill &&
        rename &&
        ((from ?? selected).startsWith('$path/') || path.startsWith('${from ?? selected}/'))) {
      return false;
    }
    if (_directories.any((dir) => dir == path || dir.startsWith('$path/'))) return false;
    return !docs.keys.any(
      (p) =>
          p.isNotEmpty &&
          !(rename && p == (from ?? selected)) &&
          (p == path || p.startsWith('$path/') || path.startsWith('$p/')),
    );
  }

  // Moving or deleting the last child must not remove its parent as a side effect.
  void _retainParent(String path) {
    if (!isSkill || !path.contains('/')) return;
    final parent = path.substring(0, path.lastIndexOf('/'));
    if (_directories.length < 64 && !folders.contains('$parent/')) _directories.add(parent);
  }

  void put(String path, {required bool rename, String? from, String content = ''}) {
    final origin = from ?? selected;
    if (rename && !docs.containsKey(origin)) return;
    if (!valid(path, rename: rename, from: origin) || !allowFiles || (rename && fixed.contains(origin))) {
      return;
    }
    if (!rename) _skillPreview = false;
    docs[path] = rename ? docs.remove(origin)! : _Document(content, preview: false);
    docs[path]!.wasChanged = changed(path);
    if (rename) _retainParent(origin);
    select(path);
  }

  void remove([String? target]) {
    final path = target ?? selected;
    if (!allowFiles || fixed.contains(path) || docs.length == 1) return;
    final removed = docs.remove(path);
    if (removed == null) return;
    _retainParent(path);
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
    select(path == selected ? docs.keys.first : selected);
  }

  @override
  void dispose() {
    treeController.dispose();
    for (final d in docs.values) {
      d.dispose();
    }
    super.dispose();
  }
}

class _Document {
  _Document(this.original, {required this.preview});
  final String original;
  bool preview;
  bool wrap = true;
  final focus = FocusNode();
  // re_editor also notifies its controller while attaching it during build.
  // Only listen to actual editor events for the toolbar and cursor display.
  final edits = ValueNotifier(0);
  final headingOpen = ValueNotifier(false);
  CodeLineSelection? headingSelection;
  bool wasChanged = false;
  final scroll = CodeScrollController();
  CodeLineEditingController? _code;
  // The editor normalizes mixed line endings. Merely opening a document, or
  // undoing every edit, must still yield the original text.
  late final String _normalized;
  CodeLineEditingController get code {
    if (_code case final code?) return code;
    final code = CodeLineEditingController.fromText(
      original,
      CodeLineOptions(lineBreak: original.contains('\r\n') ? TextLineBreak.crlf : TextLineBreak.lf),
    );
    _normalized = code.text;
    return _code = code;
  }

  CodeFindController? _find;
  CodeFindController get find => _find ??= CodeFindController(code);
  String get text {
    final text = _code?.text;
    return text == null || text == _normalized ? original : text;
  }

  void dispose() {
    edits.dispose();
    headingOpen.dispose();
    focus.dispose();
    scroll.verticalScroller.dispose();
    scroll.horizontalScroller.dispose();
    scroll.dispose();
    _find?.dispose();
    _code?.dispose();
  }
}

class AssetContent extends StatefulWidget {
  const AssetContent(this.draft, {super.key});
  final AssetDocuments draft;
  @override
  State<AssetContent> createState() => _AssetContentState();
}

class _AssetContentState extends State<AssetContent> {
  AssetDocuments get draft => widget.draft;
  String label(String path) => path.isEmpty ? 'SKILL.md' : path;
  Future<void> pathDialog({required bool rename, bool duplicate = false}) async {
    final l = context.l10n;
    if (draft.isSkill) {
      return skillDialog(path: draft.selected, rename: rename, duplicate: duplicate);
    }
    final initial = duplicate ? draft._current.text : '';
    final initialPath = rename || duplicate ? draft.selected : '';
    var value = initialPath;
    var invalid = false;
    final result = await showTRDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          void submit() {
            if (!draft.valid(value.trim(), rename: rename)) {
              update(() => invalid = true);
              return;
            }
            Navigator.pop(c, value.trim());
          }

          return AppEditor(
            changed: value != initialPath,
            title: Text(
              duplicate
                  ? l.commonDuplicate
                  : rename
                  ? l.draftMove
                  : l.skillsAddFile,
            ),
            content: TRSettingsForm(
              children: [
                TRTextField(
                  label: l.skillsPath,
                  autofocus: true,
                  initialValue: initialPath,
                  placeholder: 'references/guide.md',
                  errorText: invalid ? l.draftPathError : null,
                  onChanged: (v) => update(() {
                    value = v;
                    invalid = false;
                  }),
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            primaryAction: TRButton(
              intent: AppAction.commit,
              onPressed: submit,
              child: Text(
                duplicate
                    ? l.commonDuplicate
                    : rename
                    ? l.homeRename
                    : l.skillsAddFile,
              ),
            ),
          );
        },
      ),
    );
    if (mounted && result != null) draft.put(result, rename: rename, content: initial);
  }

  Future<void> remove([String? target]) async {
    final path = target ?? draft.selected;
    final l = context.l10n;
    final yes = await confirmSettingsDanger(
      context,
      title: l.commonDeletePrompt(path),
      action: l.commonDelete,
    );
    if (mounted && yes == true) draft.remove(path);
  }

  List<TRTreeNavItem<String>> nodes(String prefix, List<String> paths, ValueChanged<String> select) {
    final folders = <String, List<String>>{};
    final leaves = <TRTreeNavItem<String>>[];
    for (final p in paths) {
      final name = p.substring(prefix.length);
      final slash = name.indexOf('/');
      if (slash >= 0 && (prefix.split('/').length <= 12 || name.endsWith('/'))) {
        final part = prefix.split('/').length <= 12 ? name.substring(0, slash + 1) : name;
        final nested = folders[part] ??= [];
        if (name != part) nested.add(p);
      } else {
        leaves.add(
          TRTreeNavLeaf(
            value: 'file:$p',
            label: treeLabel(p, label(name), onTap: () => select(p)),
            leading: Icon(
              p.isEmpty
                  ? LucideIcons.bookOpen
                  : draft.locked.contains(p)
                  ? LucideIcons.lockKeyhole
                  : p.endsWith('.js')
                  ? LucideIcons.fileCode
                  : LucideIcons.fileText,
            ),
            trailing: treeActions(p),
          ),
        );
      }
    }
    return [
      if (prefix.isEmpty && paths.contains('')) leaves.removeAt(0),
      for (final f in folders.entries)
        TRTreeNavGroup(
          value: 'dir:$prefix${f.key}',
          label: treeLabel(
            prefix + f.key,
            f.key.substring(0, f.key.length - 1),
            onTap: f.value.isEmpty ? null : () => draft.treeController.toggle('dir:$prefix${f.key}'),
          ),
          initiallyExpanded: true,
          leading: const Icon(LucideIcons.folder),
          trailing: draft.isSkill ? folderMenu(prefix + f.key) : null,
          children: nodes(prefix + f.key, f.value, select),
        ),
      ...leaves,
    ];
  }

  Widget tree(ValueChanged<String> select) => TRTreeNav<String>.controlled(
    explorer: true,
    controller: draft.treeController,
    items: nodes('', [...draft.docs.keys, for (final dir in draft.directories) '$dir/']..sort(), select),
    value: 'file:${draft.selected}',
    onValueChange: (v) {
      if (v == null) return;
      if (v.startsWith('file:')) select(v.substring(5));
    },
  );
  Future<void> choose() async {
    final choice = await showTRPanel<({String? path})>(
      context: context,
      title: Text(context.l10n.settingsFiles),
      contentBuilder: (c) =>
          ListenableBuilder(listenable: draft, builder: (_, _) => tree((p) => Navigator.pop(c, (path: p)))),
      actionsBuilder: !draft.isSkill || !draft.allowFiles
          ? null
          : (c) => TRActionGroup(
              children: [
                TRButton(
                  appearance: AppAction.auxiliary,
                  leading: const Icon(LucideIcons.folderPlus),
                  onPressed: () => skillDialog(folder: true),
                  child: Text(c.l10n.projectNewFolder),
                ),
                TRButton(
                  leading: const Icon(LucideIcons.filePlus),
                  onPressed: () => Navigator.pop(c, (path: null)),
                  child: Text(c.l10n.skillsAddFile),
                ),
              ],
            ),
    );
    if (!mounted || choice == null) return;
    if (choice.path case final path?) {
      draft.select(path);
    } else {
      await pathDialog(rename: false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: draft,
    builder: (context, _) => LayoutBuilder(
      builder: (context, box) {
        final l = context.l10n;
        final path = draft.selected;
        final d = draft._current;
        final locked = draft.locked.contains(path);
        final split = draft.showFiles && box.maxWidth >= TRBreakpoints.compact;
        final ext = path.isEmpty ? 'md' : path.split('.').last.toLowerCase();
        final markdown = ext == 'md' || ext == 'markdown';
        final preview = markdown && draft.preview;
        TRPaneAction action(String title, IconData icon, VoidCallback press) =>
            TRPaneAction(label: title, icon: icon, iconOnly: true, onPressed: press);
        Widget button(String title, IconData icon, VoidCallback press) =>
            TRIconButton(appearance: AppAction.auxiliary, label: title, icon: Icon(icon), onPressed: press);
        final canSplit =
            draft.isSkill &&
            markdown &&
            split &&
            box.maxWidth * (1 - draft.ratio) >= ProductLayout.documentSplitMinWidth;
        final alongside = canSplit && draft._sideBySide;
        final toolbar = _DocumentHeader(
          extra: draft.isSkill ? skillActions(path) : const [],
          alongside: alongside,
          onSplit: canSplit ? () => draft.setSplit(true) : null,
          draft: draft,
          split: split,
          choose: choose,
          add: () => pathDialog(rename: false),
          move: () => pathDialog(rename: true),
          duplicate: () => pathDialog(rename: false, duplicate: true),
          remove: remove,
          toggle: markdown && !locked ? draft.togglePreview : null,
        );
        Widget layout(Widget? search) {
          Widget rendered() => SingleChildScrollView(
            key: PageStorageKey(d),
            child: SelectionArea(
              child: ChatMarkdown(
                d.text,
                onRelativeLink: (href) {
                  final link = resolveReference(path, href);
                  final target = draft.isSkill && link == 'SKILL.md' ? '' : link;
                  if (target != null && draft.docs.containsKey(target)) draft.select(target);
                },
              ),
            ),
          );
          // Edit and preview share one frame, so switching keeps the text in place.
          final editor = _DocumentSource(
            key: ObjectKey(d),
            draft: draft,
            ext: ext,
            locked: locked,
            markdown: markdown,
            preview: preview,
            search: search,
            toggleWrap: () => setState(() => d.wrap = !d.wrap),
            child: preview ? rendered() : _source(d, ext, locked),
          );
          return TRDocumentLayout(
            toolbar: toolbar,
            child: alongside
                ? TRSplitView(
                    insetDivider: true,
                    first: editor,
                    second: ValueListenableBuilder(
                      valueListenable: d.edits,
                      builder: (_, _, _) => rendered(),
                    ),
                    ratio: draft.previewRatio,
                    minFirstExtent: TRMeasurements.splitPaneMinExtent,
                    minSecondExtent: TRMeasurements.splitPaneMinExtent,
                    separatorLabel: l.viewerResize,
                    onRatioChanged: (v) => setState(() => draft.previewRatio = v),
                  )
                : editor,
          );
        }

        final content = preview
            ? layout(null)
            : ValueListenableBuilder(
                valueListenable: d.find,
                builder: (context, state, _) => layout(
                  state == null
                      ? null
                      : TRDocumentSearch(
                          find: TRTextField(
                            controller: d.find.findInputController,
                            textInputAction: TextInputAction.search,
                            focusNode: d.find.findInputFocusNode,
                            placeholder: l.commonSearch,
                            onSubmitted: (_) => d.find.nextMatch(),
                          ),
                          findActions: [
                            button(l.draftPrevious, LucideIcons.arrowUp, d.find.previousMatch),
                            button(l.draftNext, LucideIcons.arrowDown, d.find.nextMatch),
                            button(l.windowClose, LucideIcons.x, d.find.close),
                          ],
                          replace: locked
                              ? null
                              : TRTextField(
                                  controller: d.find.replaceInputController,
                                  focusNode: d.find.replaceInputFocusNode,
                                  placeholder: l.draftReplace,
                                ),
                          replaceActions: [
                            button(l.draftReplace, LucideIcons.replace, d.find.replaceMatch),
                            button(l.draftReplaceAll, LucideIcons.replaceAll, d.find.replaceAllMatches),
                          ],
                        ),
                ),
              );
        if (!split) return content;
        return TRSplitView(
          insetDivider: true,
          first: TRDocumentLayout(
            toolbar: TRDocumentToolbar(
              title: AppText.secondary(l.settingsFiles),
              actions: [
                if (draft.isSkill)
                  action(l.projectNewFolder, LucideIcons.folderPlus, () => skillDialog(folder: true)),
                if (draft.allowFiles)
                  action(l.skillsAddFile, LucideIcons.filePlus, () => pathDialog(rename: false)),
              ],
            ),
            child: SingleChildScrollView(child: tree(draft.select)),
          ),
          second: content,
          ratio: draft.ratio,
          minFirstExtent: TRMeasurements.splitPaneMinExtent,
          minSecondExtent: TRMeasurements.overlayWidthSm,
          separatorLabel: l.viewerResize,
          onRatioChanged: (v) => setState(() => draft.ratio = v),
        );
      },
    ),
  );

  Widget _source(_Document d, String ext, bool locked) {
    final mode = switch (ext) {
      'js' || 'mjs' => langJavascript,
      'json' => langJson,
      'md' || 'markdown' => langMarkdown,
      'py' => langPython,
      'yml' || 'yaml' => langYaml,
      _ => null,
    };
    final colors = context.tinyrackTheme;
    return CodeEditor(
      key: ObjectKey(d),
      controller: d.code,
      focusNode: d.focus,
      scrollController: d.scroll,
      padding: TRDocumentLayout.codePadding,
      findController: d.find,
      readOnly: locked,
      findBuilder: (_, _, _) => const PreferredSize(preferredSize: Size.zero, child: SizedBox.shrink()),
      wordWrap: d.wrap,
      style: CodeEditorStyle(
        fontFamily: TRTypography.code.fontFamily,
        // The mono face lacks Hangul, including isolated IME consonants.
        fontFamilyFallback: [TRTypography.body.fontFamily!],
        fontSize: TRTypography.code.fontSize,
        fontHeight: TRTypography.code.height,
        textColor: colors.text,
        backgroundColor: colors.surfaceMuted,
        codeTheme: mode == null
            ? null
            : CodeHighlightTheme(
                languages: {ext: CodeHighlightThemeMode(mode: mode)},
                theme: {
                  'root': TextStyle(color: colors.text),
                  for (final key in ['keyword', 'attr', 'type', 'section', 'title', 'built_in'])
                    key: TextStyle(color: colors.infoForeground),
                  for (final key in ['string', 'regexp', 'link'])
                    key: TextStyle(color: colors.successForeground),
                  for (final key in ['number', 'literal', 'symbol'])
                    key: TextStyle(color: colors.warningForeground),
                  'comment': TextStyle(color: colors.textMuted),
                },
              ),
      ),
      indicatorBuilder: (context, controller, chunks, notifier) => DefaultCodeLineNumber(
        controller: controller,
        notifier: notifier,
        textStyle: TRTypography.code.copyWith(color: colors.textMuted),
        focusedTextStyle: TRTypography.code.copyWith(color: colors.text),
      ),
      onChanged: (value) {
        // Reattaching the editor when a split opens or closes can fire a
        // synchronous selection notification while its sibling is building.
        if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) return;
        d.edits.value++;
        if (value.codeLines != d.code.preValue?.codeLines) draft._edited(d);
      },
    );
  }
}

Future<void> openAssetEditor(
  BuildContext context,
  AssetDocuments draft,
  String title,
  Future<void> Function() save, {
  bool confirmExit = false,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = MaterialPageRoute<void>(
    fullscreenDialog: true,
    builder: (c) => _AssetPage(draft, title, save, confirmExit),
  );
  await navigator.push(route);
  await route.completed;
}

class _AssetPage extends StatefulWidget {
  const _AssetPage(this.draft, this.title, this.save, this.confirmExit);
  final AssetDocuments draft;
  final String title;
  final Future<void> Function() save;
  final bool confirmExit;
  @override
  State<_AssetPage> createState() => _AssetPageState();
}

class _AssetPageState extends State<_AssetPage> with CommandLane, SettingsEditorController {
  @override
  bool get dirty => widget.confirmExit && widget.draft.dirty;
  @override
  bool get saving => commandBusy;
  String? error;
  Future<void> save() async {
    if (!widget.draft.dirty) return;
    await runCommand(() async {
      final draft = widget.draft;
      final files = draft.files;
      final directories = draft.directories;
      try {
        await widget.save();
        if (!mounted) return;
        draft.markSaved(files, directories: directories);
        // A file import started earlier can finish during the save. Keep the
        // editor open rather than discarding content that was not sent.
        if (!draft.dirty) Navigator.pop(context);
      } catch (e) {
        if (mounted) setState(() => error = e.toString());
      }
    }, onStart: () => error = null);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.draft,
    builder: (context, _) => PopScope<void>(
      canPop: !commandBusy && !dirty,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || commandBusy) return;
        if (await confirmExit() && context.mounted) Navigator.pop(context);
      },
      child: TRSurface.page(
        child: SafeArea(
          child: SaveBindings(
            save: commandBusy || !widget.draft.dirty ? null : save,
            child: Column(
              children: [
                TRPaneHeader.standard(
                  divider: false,
                  leading: TRPaneLeading.icon(
                    icon: LucideIcons.arrowLeft,
                    label: context.l10n.commonBack,
                    onPressed: () => Navigator.maybePop(context),
                  ),
                  title: TRPaneTitle.text(widget.title),
                  paneActions: [
                    TRPaneAction(
                      label: context.l10n.commonSave,
                      icon: LucideIcons.save,
                      iconOnly: true,
                      loading: commandBusy,
                      onPressed: commandBusy || !widget.draft.dirty ? null : save,
                      intent: AppAction.commit,
                    ),
                  ],
                ),
                if (error != null)
                  Flexible(
                    flex: 1,
                    fit: FlexFit.loose,
                    child: SingleChildScrollView(child: ErrorAlert(error!)),
                  ),
                Expanded(
                  flex: 4,
                  child: AbsorbPointer(
                    absorbing: commandBusy,
                    child: ExcludeFocus(
                      excluding: commandBusy,
                      child: TRDocumentLayout(page: true, child: AssetContent(widget.draft)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
