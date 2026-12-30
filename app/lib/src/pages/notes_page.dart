import '../command_lane.dart';

import 'dart:async';

import 'settings_page.dart' show SettingsCategory;
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

import 'markdown_draft.dart';

import 'package:go_router/go_router.dart';

import '../router.dart';
import '../session.dart';
import '../loading.dart';
import '../text_roles.dart';
import '../widgets.dart';

class NotesPage extends StatefulWidget {
  const NotesPage({
    required this.session,
    this.leading,
    this.id,
    this.project,
    this.viewer = false,
    this.autofocus = false,
    super.key,
  });
  final bool viewer, autofocus;
  final String? id, project;
  final AppSession session;
  final Widget? leading;
  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage>
    with LiveResources, ReloadOnReturn, CommandLane, SettingsAsyncAction, SettingsEditorController {
  @override
  AppSession get actionSession => widget.session;
  @override
  void reload() {
    if (viewing) _request();
  }

  bool get viewing => widget.viewer && !editing;
  bool get editing => widget.id != null;
  @override
  bool get dirty =>
      initialized &&
      ((widget.id == 'new' && project != widget.project) ||
          // The server trims titles, so outer whitespace is not a change.
          title.text.trim() != (current?.title ?? '').trim() ||
          body.text != (current?.content ?? ''));
  // Length limits stay with the server, whose error explains them.
  bool get _canSave => dirty && title.text.trim().isNotEmpty && body.text.trim().isNotEmpty;
  bool? _shownCanSave;
  void _draftChanged() {
    if (mounted && _canSave != _shownCanSave) setState(() {});
  }

  @override
  bool get saving => busy && initialized && !_initializing;
  bool _initializing = false;
  bool _listReady = false;

  void _finish() {
    if (!mounted) return;
    releaseDraft();
    if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
  }

  late final api = widget.session.api;
  late bool searching = widget.autofocus;
  final search = TextEditingController(), title = TextEditingController(), body = TextEditingController();
  List<Project> projects = [];
  List<Note> notes = [];
  // The server counts raw rows. An insertion ahead of an offset can repeat
  // an ID, so a deduplicated card count is not a continuation position.
  int _offset = 0;
  String? access, project;
  String appliedSearch = '';
  bool more = false;
  Note? current;
  Query<Note> get _detail {
    final id = widget.id!;
    final scope = widget.project;
    return widget.session.queries.key(('notes', (scope, id)), (api) => api.readNote(id, scope));
  }

  // Cache only the first, unfiltered page, never arbitrary search text.
  Query<(List<Note>, bool)> _firstPage(String? scope) => scope == null
      ? Queries.notes
      : widget.session.queries.key(('notes', scope), (api) => api.searchNotes(scope, '', 0));

  void _apply(Note note) {
    current = note;
    if (title.text != note.title) title.text = note.title;
    if (body.text != note.content) body.text = note.content;
    initialized = true;
  }

  bool initialized = false, appending = false;
  @override
  void initState() {
    super.initState();
    if (editing) protect(widget.session, SettingsDraft.note);
    project = widget.project;
    final queries = widget.session.queries;
    if (viewing || editing) {
      projects = queries.peek(Queries.projects) ?? [];
    } else {
      access = queries.peek(Queries.noteAccess);
      initialized = access != null;
    }
    if (editing && widget.id != 'new') {
      final cached = queries.peek(_detail);
      if (cached != null) _apply(cached);
    }
    if (editing) {
      title.addListener(_draftChanged);
      body.addListener(_draftChanged);
    }
    if (viewing) {
      search.addListener(_searchChanged);
      final cached = queries.peek(_firstPage(project));
      if (cached != null) {
        initialized = true;
        _listReady = true;
        notes = cached.$1;
        _offset = notes.length;
        more = cached.$2;
      }
    }
    _initializing = true;
    initialize();
    watchResources(widget.session, viewing || editing ? {'notes', 'projects'} : {'settings'}, _sync);
  }

  Timer? _debounce;
  String _input = '';
  bool _composing = false, _queued = false, _syncing = false;
  int _revision = 0;
  bool _syncFailed = false;

  // A composing-only change (including commit) need not fire onChanged.
  void _searchChanged() {
    final value = search.value;
    final composing = value.isComposingRangeValid && !value.composing.isCollapsed;
    if (_input == value.text && composing == _composing) return;
    _input = value.text;
    _composing = composing;
    _revision++;
    _debounce?.cancel();
    if (!composing) {
      _debounce = Timer(const Duration(milliseconds: 300), () {
        _debounce = null;
        _request();
      });
    }
    // Remove stale empty-state and pagination actions while composing or debouncing.
    if (notes.isEmpty || more) setState(() {});
  }

  bool get _waiting => _composing || (_debounce?.isActive ?? false);
  void _request() {
    _queued = true;
    _drain();
  }

  void _drain() {
    if (!mounted || !_queued || busy || _syncing || _waiting) return;
    _queued = false;
    if (!initialized) {
      initialize();
    } else {
      runRead(load);
    }
  }

  Future<void> _sync() async {
    if (busy || _waiting || _queued) throw const RetryResource();
    final revision = _revision;
    _syncing = true;
    try {
      if (editing) {
        if (dirty) throw const RetryResource();
        final queries = widget.session.queries;
        final folders = await queries.fresh(Queries.projects);
        if (!mounted) return;
        final note = widget.id == 'new' ? null : await queries.fresh(_detail);
        if (!mounted) return;
        if (busy || dirty || revision != _revision) throw const RetryResource();
        setState(() {
          projects = folders;
          if (note != null) _apply(note);
          initialized = true;
          error = null;
        });
      } else if (viewing) {
        await _readList(revision);
      } else {
        final permission = await widget.session.queries.fresh(Queries.noteAccess);
        if (!mounted) return;
        if (busy || revision != _revision) throw const RetryResource();
        setState(() {
          access = permission;
          initialized = true;
          if (_syncFailed) error = null;
          _syncFailed = false;
        });
      }
    } on ApiException catch (e) {
      if (mounted && !busy && revision == _revision && error == null) {
        setState(() {
          _syncFailed = true;
          readFailed(e.message, viewing ? _request : initialize);
        });
      }
      rethrow;
    } finally {
      _syncing = false;
      _drain();
    }
  }

  Future<void> _readList(int revision) async {
    final folders = await widget.session.queries.fresh(Queries.projects);
    final scope = folders.any((p) => p.id == project) ? project : null;
    final results = <Note>[];
    bool hasMore;
    do {
      if (!mounted) return;
      if (revision != _revision) throw const RetryResource();
      final page = appliedSearch.isEmpty && results.isEmpty
          ? await widget.session.queries.fresh(_firstPage(scope))
          : await api.searchNotes(scope, appliedSearch, results.length);
      results.addAll(page.$1);
      hasMore = page.$2 && page.$1.isNotEmpty;
    } while (hasMore && results.length < _offset);
    if (!mounted) return;
    if (revision != _revision) throw const RetryResource();
    setState(() {
      projects = folders;
      project = scope;
      _listReady = true;
      _offset = results.length;
      notes = {for (final n in results) n.id: n}.values.toList();
      more = hasMore;
      initialized = true;
      _syncFailed = false;
      error = null;
    });
  }

  Future<void> initialize() => runRead(() async {
    if (!editing && !viewing) {
      access = await widget.session.queries.fetch(Queries.noteAccess);
      initialized = true;
      return;
    }
    projects = await widget.session.queries.fetch(Queries.projects);
    if (!mounted) return;
    if (editing) {
      if (widget.id == 'new') {
        initialized = true;
      } else {
        final note = await widget.session.queries.fetch(_detail);
        if (mounted && !dirty) _apply(note);
      }
      return;
    }
    initialized = true;
    // Once projects are ready, a failed search should retry only the list.
    // Drain it as its own read, also respecting active IME composition.
    _queued = true;
  });

  @override
  void dispose() {
    _debounce?.cancel();
    search.dispose();
    title.dispose();
    body.dispose();
    super.dispose();
  }

  @override
  void settled() {
    _initializing = false;
    _revision++;
    appending = false;
    if (_queued) scheduleMicrotask(_drain);
  }

  bool get _readBlocked => busy || _syncing || _queued || _waiting;

  @override
  bool get canRetryRead => !_readBlocked;

  void _loadMore() {
    if (!mounted || _readBlocked || !more || search.text.trim() != appliedSearch) return;
    final scope = project;
    final term = appliedSearch;
    final offset = _offset;
    runRead(() async {
      if (project != scope || search.text.trim() != term || appliedSearch != term || _offset != offset) {
        return;
      }
      await load(append: true);
    });
  }

  Future<void> load({bool append = false}) async {
    _syncFailed = false;
    appending = append;
    final revision = _revision;
    final term = search.text.trim();
    try {
      // Keep the loaded range on return from an editor so the list can
      // retain its scroll position even when the edited note is on page 2+.
      final target = !append && term == appliedSearch ? _offset : 0;
      final rows = <Note>[];
      bool hasMore;
      do {
        final offset = append ? _offset : rows.length;
        final page = term.isEmpty && offset == 0
            ? await widget.session.queries.fetch(_firstPage(project))
            : await api.searchNotes(project, term, offset);
        if (!mounted || revision != _revision) return;
        rows.addAll(page.$1);
        hasMore = page.$2 && page.$1.isNotEmpty;
      } while (hasMore && rows.length < target);
      appliedSearch = term;
      _listReady = true;
      _offset = (append ? _offset : 0) + rows.length;
      notes = {
        if (append)
          for (final n in notes) n.id: n,
        for (final n in rows) n.id: n,
      }.values.toList();
      more = hasMore;
    } on Exception catch (e) {
      if (revision == _revision || (e is ApiException && e.unauthorized)) rethrow;
    }
  }

  void open(Note? note) {
    context.go(Routes.note(note?.id ?? 'new', note == null ? project : note.project));
  }

  Future<void> remove(Note note, String scopeLabel) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: l.notesDelete,
      action: l.commonDelete,
      description: [
        note.title,
        l.scheduleScopeValue(scopeLabel),
        l.commonIrreversible,
        if (dirty) l.discardChanges,
      ].join('\n'),
    );
    if (ok == true && mounted && current == note) {
      await run(() async {
        await api.deleteNote(note);
        _finish();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    _shownCanSave = _canSave;
    final scope = current == null ? project : current!.project;
    String label(String? id) =>
        id == null ? context.l10n.notesGlobal : projects.where((p) => p.id == id).firstOrNull?.name ?? id;
    final l = context.l10n;
    void changeScope(String? v) {
      if (v == null || v == (project ?? '')) return;
      setState(() {
        project = v.isEmpty ? null : v;
        if (viewing) {
          _revision++;
          final cached = search.text.trim().isEmpty ? widget.session.queries.peek(_firstPage(project)) : null;
          _listReady = cached != null;
          notes = cached?.$1 ?? [];
          _offset = notes.length;
          more = cached?.$2 ?? false;
        }
      });
      if (viewing) _request();
    }

    Widget scopePicker() => TRSelect<String>.controlled(
      label: l.scheduleScope,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: initialized && !busy,
      value: project ?? '',
      items: [
        TRSelectItem(value: '', label: l.notesGlobal),
        for (final p in projects) TRSelectItem(value: p.id, label: p.name),
      ],
      onValueChange: changeScope,
    );
    final hasScope = projects.isNotEmpty || project != null;
    final create = CollectionCreate(l.notesNew, () => open(null));
    final scopeTitle = project == null ? null : '${l.scheduleScope}: ${label(project)}';
    final canAppend = viewing && more && !_readBlocked && appliedSearch == search.text.trim();
    return SettingsPage(
      collection: viewing && notes.isNotEmpty
          ? SliverMainAxisGroup(
              key: ValueKey((project, appliedSearch)),
              slivers: [
                if (scopeTitle != null)
                  SliverToBoxAdapter(child: TRSettingsSection.heading(title: scopeTitle)),
                _NoteGrid(notes: notes, open: open),
              ],
            )
          : null,
      next: canAppend ? _loadMore : null,
      tools: viewing
          ? BrowseTools(
              controller: search,
              placeholder: l.notesSearch,
              changed: (_) => _searchChanged(),
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: !hasScope
                  ? null
                  : BrowseTools.choices(
                      label: l.scheduleScope,
                      items: {'': l.notesGlobal, for (final p in projects) p.id: p.name},
                      value: project ?? '',
                      change: changeScope,
                      enabled: initialized && !busy,
                    ),
            )
          : null,
      pattern: editing
          ? Editing(
              dirty: dirty,
              valid: initialized && _canSave,
              label: context.l10n.commonSave,
              busy: saving,
              save: !initialized || busy || !_canSave
                  ? null
                  : () {
                      if (busy || !_canSave) return;
                      run(() async {
                        await api.saveNote(scope, current, title.text, body.text);
                        _finish();
                      });
                    },
            )
          : viewing
          ? Collection(create: create)
          : const Preferences(),
      leading: widget.leading,
      heading: editing
          ? SettingsHeading.secondary(widget.id == 'new' ? l.notesNew : l.notesSingle)
          : viewing
          ? SettingsHeading.secondary(l.notesTitle)
          : const SettingsHeading.category(SettingsCategory.notes),
      error: error,
      retry: retryRead,
      children: [
        if (editing && (initialized || busy)) ...[
          AppText.support(
            widget.id == 'new' && hasScope ? l.notesMarkdown : '${label(scope)} · ${l.notesMarkdown}',
          ),
          if (!initialized)
            LoadingRegion(
              child: TRFlowColumn.pageGroups(
                mainAxisSize: MainAxisSize.max,
                children: [
                  TRSettingsForm(
                    children: [
                      if (widget.id == 'new' && hasScope)
                        TRSelect<String>.loading(label: l.scheduleScope, loadingLabel: l.demoLoading),
                      LoadingField(inlineValue: true, label: l.notesName),
                    ],
                  ),
                  MarkdownDraft.loading(minLines: 8, preview: widget.id != 'new'),
                ],
              ),
            )
          else ...[
            TRSettingsForm(
              children: [
                if (widget.id == 'new' && hasScope) scopePicker(),
                TRTextField(
                  inlineValue: true,
                  label: context.l10n.notesName,
                  controller: title,
                  enabled: !saving,
                ),
              ],
            ),
            MarkdownDraft(
              controller: body,
              initiallyPreview: current != null,
              minLines: 8,
              placeholder: context.l10n.notesPlaceholder,
              enabled: !saving,
            ),
            if (current case final note?)
              TRSettingsGroup(
                children: [
                  settingsDangerRow(
                    label: l.commonDelete,
                    busy: busy,
                    dirty: dirty,
                    onPressed: () => remove(note, label(note.project)),
                  ),
                ],
              ),
          ],
        ] else if (!editing && !viewing) ...[
          if (initialized || busy) ...[
            TRSettingsForm(
              key: SettingsTarget.anchor(context, 'access'),
              children: [
                accessChoice(
                  context,
                  label: l.notesAccess,
                  access: initialized ? access : null,
                  enabled: !busy,
                  descriptions: (off: l.notesAccessHint, read: l.notesReadChoice, write: l.notesWriteChoice),
                  onChanged: (v) => run(() async {
                    _syncFailed = false;
                    await api.setNoteAccess(v);
                    access = v;
                  }),
                ),
              ],
            ),
          ],
        ] else if (viewing) ...[
          if (notes.isEmpty && !_waiting && !_queued && error == null)
            ...settingsCollection<Note>(
              section: scopeTitle == null
                  ? null
                  : (child) => TRSettingsSection(title: scopeTitle, child: child),
              items: notes.isEmpty && busy && (!_listReady || appliedSearch != search.text.trim())
                  ? null
                  : notes,
              error: error,
              skeleton: const _NoteGrid(),
              empty: appliedSearch.isEmpty
                  ? create.empty(title: l.notesNone, description: create.label)
                  : SettingsEmptyState.clearFilters(
                      l.notesEmpty,
                      description: l.filesClear,
                      clear: search.clear,
                    ),
              content: (_) => const [],
            ),
          if (error == null && more && search.text.trim() == appliedSearch)
            TRButton(
              loading: appending,
              onPressed: canAppend ? _loadMore : null,
              child: Text(l.commonLoadMore),
            ),
        ],
      ],
    );
  }
}

/// The browser already selects one scope, so cards can use the whole
/// preview for note content instead of repeating the same project name.
class _NoteGrid extends StatelessWidget {
  const _NoteGrid({this.notes, this.open});
  final List<Note>? notes;
  final ValueChanged<Note>? open;

  @override
  Widget build(BuildContext context) => (notes == null ? TRPreviewGrid.new : TRPreviewGrid.sliver)(
    itemCount: notes?.length,
    itemBuilder: (context, i) => notes == null
        ? const TRCard(
            padding: TRCardPadding.md,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [LoadingLine(.65), LoadingLine(.96), LoadingLine(.82), LoadingLine(.4)],
            ),
          )
        : _NotePreview(note: notes![i], onOpen: () => open!(notes![i])),
  );
}

class _NotePreview extends StatelessWidget {
  const _NotePreview({required this.note, required this.onOpen});
  final Note note;
  final VoidCallback onOpen;

  static final _heading = RegExp(r'^#{1,6}\s+', multiLine: true);
  static final _bullet = RegExp(r'^[-*+]\s+', multiLine: true);
  @override
  Widget build(BuildContext context) {
    final preview = note.content.trim().replaceAll(_heading, '').replaceAll(_bullet, '• ');
    return FocusableActionDetector(
      mouseCursor: SystemMouseCursors.click,
      actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => onOpen())},
      child: Builder(
        builder: (context) => Semantics(
          button: true,
          child: TRPressTarget(
            onTap: onOpen,
            child: TRCard(
              semanticContainer: false,
              padding: TRCardPadding.md,
              focused: Focus.of(context).hasFocus,
              child: TRFlowColumn.related(
                mainAxisSize: MainAxisSize.max,
                children: [
                  AppText.label(
                    note.title,
                    weight: TRTextWeight.strong,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Expanded(child: AppText.support(preview, overflow: TextOverflow.ellipsis)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
