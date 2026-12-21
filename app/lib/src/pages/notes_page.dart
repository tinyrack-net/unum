import 'dart:async';

import 'settings_page.dart' show SettingsCategory;
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

import 'markdown_draft.dart';

import 'package:go_router/go_router.dart';

import '../router.dart';
import '../session.dart';
import '../loading.dart';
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
    with LiveResources, ReloadOnReturn, SettingsAsyncAction, SettingsEditorController {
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
          title.text != (current?.title ?? '') ||
          body.text != (current?.content ?? ''));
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
    if (viewing) {
      search.addListener(_searchChanged);
      final cached = queries.peek(_firstPage(project));
      if (cached != null) {
        initialized = true;
        _listReady = true;
        notes = cached.$1;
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
      run(load);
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
          error = e.message;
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
    } while (hasMore && results.length < notes.length);
    if (!mounted) return;
    if (revision != _revision) throw const RetryResource();
    setState(() {
      projects = folders;
      project = scope;
      _listReady = true;
      notes = results;
      more = hasMore;
      initialized = true;
      _syncFailed = false;
      error = null;
    });
  }

  Future<void> initialize() => run(() async {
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
    if (!_waiting && !_queued) await load();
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

  Future<void> load({bool append = false}) async {
    _syncFailed = false;
    appending = append;
    final revision = _revision;
    final term = search.text.trim();
    try {
      // Keep the loaded range on return from an editor so the list can
      // retain its scroll position even when the edited note is on page 2+.
      final target = !append && term == appliedSearch ? notes.length : 0;
      final rows = <Note>[];
      bool hasMore;
      do {
        final offset = append ? notes.length : rows.length;
        final page = term.isEmpty && offset == 0
            ? await widget.session.queries.fetch(_firstPage(project))
            : await api.searchNotes(project, term, offset);
        if (!mounted || revision != _revision) return;
        rows.addAll(page.$1);
        hasMore = page.$2 && page.$1.isNotEmpty;
      } while (hasMore && rows.length < target);
      appliedSearch = term;
      _listReady = true;
      notes = append ? [...notes, ...rows] : rows;
      more = hasMore;
    } on Exception catch (e) {
      if (revision == _revision || (e is ApiException && e.unauthorized)) rethrow;
    }
  }

  void open(Note? note) {
    context.go(Routes.note(note?.id ?? 'new', note == null ? project : note.project));
  }

  Future<void> remove(Note note) async {
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.notesDelete,
      action: context.l10n.commonDelete,
      description: context.l10n.commonIrreversible,
    );
    if (ok == true && mounted) {
      await run(() async {
        await api.deleteNote(note);
        _finish();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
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
    return SettingsPage(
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
              label: context.l10n.commonSave,
              busy: saving,
              save: !initialized || busy
                  ? null
                  : () => run(() async {
                      await api.saveNote(scope, current, title.text, body.text);
                      _finish();
                    }),
              remove: current == null
                  ? null
                  : TRPaneAction(
                      iconOnly: true,
                      icon: LucideIcons.trash2,
                      label: context.l10n.commonDelete,
                      onPressed: busy ? null : () => remove(current!),
                    ),
            )
          : viewing
          ? Collection(create: (label: l.notesNew, invoke: () => open(null)))
          : const Preferences(),
      leading: widget.leading,
      heading: editing
          ? SettingsHeading.secondary(widget.id == 'new' ? l.notesNew : l.notesSingle)
          : viewing
          ? SettingsHeading.secondary(l.notesTitle)
          : const SettingsHeading.category(SettingsCategory.notes),
      error: error,
      retry: viewing
          ? _request
          : editing && initialized
          ? null
          : initialize,
      children: [
        if (editing && (initialized || busy)) ...[
          TRText(
            widget.id == 'new' && hasScope ? l.notesMarkdown : '${label(scope)} · ${l.notesMarkdown}',
            color: TRTextColor.muted,
            variant: TRTextVariant.bodySm,
          ),
          if (!initialized)
            LoadingRegion(
              child: Column(
                spacing: TRSpacing.large,
                children: [
                  TRSettingsForm(children: [LoadingField(label: context.l10n.notesName)]),
                  const LoadingLine(.36),
                  const LoadingField(lines: 8),
                ],
              ),
            )
          else ...[
            TRSettingsForm(
              children: [
                if (widget.id == 'new' && hasScope) scopePicker(),
                TRTextField(label: context.l10n.notesName, controller: title, enabled: !saving),
              ],
            ),
            MarkdownDraft(
              controller: body,
              initiallyPreview: current != null,
              minLines: 8,
              placeholder: context.l10n.notesPlaceholder,
              enabled: !saving,
            ),
          ],
        ] else if (!editing && !viewing) ...[
          if (initialized || busy) ...[
            TRSettingsForm(
              children: [
                if (!initialized && busy)
                  TRNavigationRow.staticContent(
                    label: Text(context.l10n.notesAccess),
                    description: Text(l.notesAccessHint),
                    trailing: const LoadingSlot(Icon(LucideIcons.chevronDown)),
                  )
                else if (initialized)
                  TRSelect<String>.controlled(
                    label: context.l10n.notesAccess,
                    helperText: l.notesAccessHint,
                    presentation: TRSelectPresentation.adaptive(context),
                    enabled: !busy,
                    value: access,
                    items: [
                      TRSelectItem(value: 'off', label: context.l10n.mcpOff),
                      TRSelectItem(value: 'read', label: context.l10n.commonReadOnly),
                      TRSelectItem(value: 'read_write', label: context.l10n.environmentsReadWrite),
                    ],
                    onValueChange: (v) {
                      if (v != null && v != access) {
                        run(() async {
                          _syncFailed = false;
                          await api.setNoteAccess(v);
                          access = v;
                        });
                      }
                    },
                  ),
              ],
            ),
          ],
        ] else if (viewing) ...[
          if (project != null) TRText('${l.scheduleScope}: ${label(project)}'),
          if (notes.isEmpty && busy && (!_listReady || appliedSearch != search.text.trim()))
            const LoadingRegion(child: _NoteGrid()),
          if (notes.isEmpty &&
              ((_listReady && appliedSearch == search.text.trim()) || !busy) &&
              !_waiting &&
              !_queued &&
              error == null)
            SettingsEmptyState.action(
              appliedSearch.isEmpty ? l.notesNone : l.notesEmpty,
              description: appliedSearch.isEmpty ? context.l10n.notesNew : context.l10n.filesClear,
              onPressed: () {
                if (appliedSearch.isEmpty) {
                  open(null);
                } else {
                  search.clear();
                }
              },
            ),
          if (notes.isNotEmpty) _NoteGrid(notes: notes, open: open),
          if (appending)
            const LoadingRegion(child: _NoteGrid())
          else if (more)
            ValueListenableBuilder(
              valueListenable: search,
              builder: (context, value, _) => value.text.trim() != appliedSearch
                  ? const SizedBox.shrink()
                  : TRButton(
                      onPressed: busy || _waiting
                          ? null
                          : () {
                              if (!_syncing && !_queued && !_waiting) run(() => load(append: true));
                            },
                      child: Text(context.l10n.commonLoadMore),
                    ),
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
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = TRSpacing.medium;
      final target = box.maxWidth < TRBreakpoints.compact
          ? TRMeasurements.measureSm
          : TRMeasurements.measureMd;
      final columns = ((box.maxWidth + gap) ~/ (target + gap)).clamp(1, 4);
      final width = (box.maxWidth - gap * (columns - 1)) / columns;
      final height = MediaQuery.textScalerOf(context)
          .scale(width.clamp(TRMeasurements.measureSm, TRMeasurements.measureMd));
      final count = notes?.length ?? columns * 2;
      Widget tile(int i) {
        if (i >= count) return const SizedBox.shrink();
        return AspectRatio(
          aspectRatio: width / height,
          child: notes == null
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

      return Column(
        spacing: gap,
        children: [
          for (var start = 0; start < count; start += columns)
            Row(
              spacing: gap,
              children: [for (var i = 0; i < columns; i++) Expanded(child: tile(start + i))],
            ),
        ],
      );
    },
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
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.small,
                children: [
                  TRText(
                    note.title,
                    variant: TRTextVariant.label,
                    weight: TRTextWeight.strong,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Expanded(
                    child: TRText(
                      preview,
                      variant: TRTextVariant.bodySm,
                      color: TRTextColor.muted,
                      overflow: TextOverflow.ellipsis,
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
}
