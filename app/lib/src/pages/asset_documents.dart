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

import '../chat/chat_markdown.dart';
import '../editor.dart' show confirmDiscard;
import '../l10n/localization.dart';
import '../widgets.dart' show snack;
import 'document_commands.dart';

part 'document_toolbar.dart';

/// The empty path is the skill body, never a file or serialized front matter.
class AssetDocuments extends ChangeNotifier {
  AssetDocuments(
    Map<String, String> files, {
    required this.selected,
    this.fixed = const {},
    this.locked = const {},
    this.allowFiles = true,
  }) {
    for (final entry in files.entries) {
      docs[entry.key] = _Document(entry.value, preview: entry.value.isNotEmpty);
    }
    saved = Map.of(files);
  }
  final Set<String> fixed, locked;
  final bool allowFiles;
  final docs = <String, _Document>{};
  late Map<String, String> saved;
  String selected;
  double ratio = .31;
  void _edited(_Document document) {
    final changedNow = changed(selected);
    if (document.wasChanged == changedNow) return;
    document.wasChanged = changedNow;
    notifyListeners();
  }

  _Document get _current => docs[selected]!;
  Map<String, String> get files => {for (final e in docs.entries) e.key: e.value.text};
  bool changed(String path) => saved[path] != docs[path]?.text;
  bool get dirty => saved.length != docs.length || docs.keys.any(changed);
  void markSaved(Map<String, String> snapshot) {
    saved = snapshot;
    for (final e in docs.entries) {
      e.value.wasChanged = changed(e.key);
    }
    notifyListeners();
  }

  void select(String path) {
    selected = path;
    notifyListeners();
  }

  bool valid(String path, {required bool rename}) {
    if (path.isEmpty ||
        path.contains('\\') ||
        path.split('/').any((s) => s.isEmpty || s == '.' || s == '..')) {
      return false;
    }
    if (docs.containsKey('') && path.split('/').first.toLowerCase() == 'skill.md') return false;
    return !docs.keys.any(
      (p) =>
          p.isNotEmpty &&
          !(rename && p == selected) &&
          (p == path || p.startsWith('$path/') || path.startsWith('$p/')),
    );
  }

  void put(String path, {required bool rename, String content = ''}) {
    if (!valid(path, rename: rename) || !allowFiles || (rename && fixed.contains(selected))) return;
    docs[path] = rename ? docs.remove(selected)! : _Document(content, preview: false);
    select(path);
  }

  void remove() {
    if (!allowFiles || fixed.contains(selected)) return;
    if (docs.length == 1) return;
    final removed = docs.remove(selected)!;
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
    select(docs.keys.first);
  }

  @override
  void dispose() {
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
  CodeLineEditingController get code => _code ??= CodeLineEditingController.fromText(
    original,
    CodeLineOptions(lineBreak: original.contains('\r\n') ? TextLineBreak.crlf : TextLineBreak.lf),
  );
  CodeFindController? _find;
  CodeFindController get find => _find ??= CodeFindController(code);
  String get text => _code?.text ?? original;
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
  const AssetContent(this.draft, {this.expand, super.key});
  final AssetDocuments draft;
  final VoidCallback? expand;
  @override
  State<AssetContent> createState() => _AssetContentState();
}

class _AssetContentState extends State<AssetContent> {
  AssetDocuments get draft => widget.draft;
  String label(String path) => path.isEmpty ? context.l10n.skillsInstructions : path;
  Future<void> pathDialog({required bool rename, bool duplicate = false}) async {
    final l = context.l10n;
    final initial = duplicate ? draft._current.text : '';
    var value = rename || duplicate ? draft.selected : '';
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

          return TRDialog(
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
                  initialValue: value,
                  placeholder: 'references/guide.md',
                  errorText: invalid ? l.draftPathError : null,
                  onChanged: (v) {
                    value = v;
                    if (invalid) update(() => invalid = false);
                  },
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
            actions: Wrap(
              alignment: WrapAlignment.end,
              runSpacing: TRSpacing.small,
              spacing: TRSpacing.small,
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
                    duplicate
                        ? l.commonDuplicate
                        : rename
                        ? l.homeRename
                        : l.skillsAddFile,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (mounted && result != null) draft.put(result, rename: rename, content: initial);
  }

  Future<void> remove() async {
    final l = context.l10n;
    final yes = await showTRAlertDialog<bool>(
      context: context,
      builder: (c) => TRAlertDialog(
        title: Text(l.commonDeletePrompt(draft.selected)),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(c),
            child: Text(l.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.commonDelete),
          ),
        ],
      ),
    );
    if (mounted && yes == true) draft.remove();
  }

  List<TRTreeNavItem<String>> nodes(String prefix, List<String> paths) {
    final folders = <String, List<String>>{};
    final leaves = <TRTreeNavItem<String>>[];
    for (final p in paths) {
      final name = p.substring(prefix.length);
      final slash = name.indexOf('/');
      if (slash >= 0 && prefix.split('/').length <= 12) {
        (folders[name.substring(0, slash + 1)] ??= []).add(p);
      } else {
        leaves.add(
          TRTreeNavLeaf(
            value: 'file:$p',
            label: Text(label(name), overflow: TextOverflow.ellipsis),
            leading: Icon(
              p.isEmpty
                  ? LucideIcons.bookOpen
                  : draft.locked.contains(p)
                  ? LucideIcons.lockKeyhole
                  : p.endsWith('.js')
                  ? LucideIcons.fileCode
                  : LucideIcons.fileText,
            ),
            trailing: draft.changed(p) ? Text('●', semanticsLabel: context.l10n.draftChanged) : null,
          ),
        );
      }
    }
    return [
      if (prefix.isEmpty && paths.contains('')) leaves.removeAt(0),
      for (final f in folders.entries)
        TRTreeNavGroup(
          value: 'dir:$prefix${f.key}',
          label: Text(f.key, overflow: TextOverflow.ellipsis),
          initiallyExpanded: true,
          leading: const Icon(LucideIcons.folder),
          children: nodes(prefix + f.key, f.value),
        ),
      ...leaves,
    ];
  }

  Widget tree(ValueChanged<String> select) => TRTreeNav<String>.controlled(
    key: ValueKey(draft.docs.keys.join('\u0000')),
    items: nodes('', draft.docs.keys.toList()..sort()),
    value: 'file:${draft.selected}',
    onValueChange: (v) {
      if (v != null && v.startsWith('file:')) select(v.substring(5));
    },
  );
  Future<void> choose() async {
    final path = await showTRDrawer<String>(
      context: context,
      builder: (c) => TRDrawer(title: Text(c.l10n.settingsFiles), content: tree((p) => Navigator.pop(c, p))),
    );
    if (mounted && path != null) draft.select(path);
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
        final multi = draft.docs.length > 1;
        final split = multi && box.maxWidth >= TRBreakpoints.compact;
        final ext = path.isEmpty ? 'md' : path.split('.').last.toLowerCase();
        final markdown = ext == 'md' || ext == 'markdown';
        final preview = markdown && d.preview;
        TRPaneAction action(String title, IconData icon, VoidCallback press) =>
            TRPaneAction(label: title, icon: icon, iconOnly: true, onPressed: press);
        Widget button(String title, IconData icon, VoidCallback press) =>
            TRIconButton(appearance: TRAppearance.ghost, label: title, icon: Icon(icon), onPressed: press);
        final toolbar = _DocumentHeader(
          draft: draft,
          split: split,
          choose: choose,
          expand: widget.expand,
          add: () => pathDialog(rename: false),
          move: () => pathDialog(rename: true),
          duplicate: () => pathDialog(rename: false, duplicate: true),
          remove: remove,
          toggle: markdown && !locked ? () => setState(() => d.preview = !d.preview) : null,
        );
        Widget layout(Widget? search) => TRDocumentLayout(
          toolbar: toolbar,
          child: preview
              ? SingleChildScrollView(
                  key: PageStorageKey(d),
                  child: SelectionArea(
                    child: ChatMarkdown(
                      d.text,
                      onRelativeLink: (href) {
                        final target = resolveReference(path, href);
                        if (target != null && draft.docs.containsKey(target)) draft.select(target);
                      },
                    ),
                  ),
                )
              : _DocumentSource(
                  key: ObjectKey(d),
                  draft: draft,
                  ext: ext,
                  locked: locked,
                  markdown: markdown,
                  search: search,
                  toggleWrap: () => setState(() => d.wrap = !d.wrap),
                  child: _source(d, ext, locked),
                ),
        );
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
        if (!split) {
          if (widget.expand == null) return content;
          // The inline skill editor is nested in the settings form. Once the
          // document reaches an edge, continue the same drag on the form.
          return NotificationListener<OverscrollNotification>(
            onNotification: (event) {
              if (event.dragDetails == null || event.metrics.axis != Axis.vertical) return false;
              final form = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
              if (form == null) return false;
              final next = (form.pixels + event.overscroll).clamp(form.minScrollExtent, form.maxScrollExtent);
              if (next == form.pixels) return false;
              form.jumpTo(next);
              return true;
            },
            child: content,
          );
        }
        return TRSplitView(
          insetDivider: true,
          first: TRDocumentLayout(
            toolbar: TRDocumentToolbar(
              title: TRText(l.settingsFiles, color: TRTextColor.muted),
              actions: [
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

class _AssetPageState extends State<_AssetPage> {
  bool busy = false;
  String? error;
  Future<void> save() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.save();
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.draft,
    builder: (context, _) => PopScope<void>(
      canPop:
          MediaQuery.viewInsetsOf(context).bottom == 0 &&
          !busy &&
          (!widget.confirmExit || !widget.draft.dirty),
      onPopInvokedWithResult: (popped, _) async {
        if (!popped && !busy && await confirmDiscard(context) && context.mounted) Navigator.pop(context);
      },
      child: TRSurface.page(
        child: SafeArea(
          child: SaveBindings(
            save: save,
            child: Column(
              children: [
                TRPaneHeader(
                  leading: TRIconButton(
                    appearance: TRAppearance.ghost,
                    icon: const Icon(LucideIcons.arrowLeft),
                    label: context.l10n.commonBack,
                    onPressed: () => Navigator.maybePop(context),
                  ),
                  title: Text(widget.title),
                  paneActions: [
                    TRPaneAction(
                      label: context.l10n.commonSave,
                      loading: busy,
                      onPressed: busy ? null : save,
                      intent: TRIntent.primary,
                    ),
                  ],
                ),
                if (error != null)
                  Flexible(
                    flex: 1,
                    fit: FlexFit.loose,
                    child: SingleChildScrollView(child: TRText(error!)),
                  ),
                Expanded(
                  flex: 4,
                  child: AbsorbPointer(
                    absorbing: busy,
                    child: ExcludeFocus(
                      excluding: busy,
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

class SaveBindings extends StatelessWidget {
  const SaveBindings({required this.save, required this.child, super.key});
  final VoidCallback save;
  final Widget child;
  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyS, control: true): save,
      const SingleActivator(LogicalKeyboardKey.keyS, meta: true): save,
    },
    child: child,
  );
}
