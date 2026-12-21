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
  bool get saving => busy && initialized;

  void _finish() {
    if (!mounted) return;
    releaseDraft();
    if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
  }

  late final api = widget.session.api;
  final search = TextEditingController(), title = TextEditingController(), body = TextEditingController();
  List<Project> projects = [];
  List<Note> notes = [];
  String? access, project;
  String appliedSearch = '';
  bool more = false;
  Note? current;
  bool initialized = false, appending = false, fetching = false;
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
    if (viewing) {
      search.addListener(_searchChanged);
      final cached = queries.peek(Queries.notes);
      if (project == null && cached != null) {
        initialized = true;
        notes = cached.$1;
        more = cached.$2;
      }
    }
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
    if (editing) {
      if (!initialized) await initialize();
      if (!initialized) throw const RetryResource();
      return;
    }
    final revision = _revision;
    _syncing = true;
    try {
      if (viewing) {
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
      final page = await api.searchNotes(scope, appliedSearch, results.length);
      results.addAll(page.$1);
      hasMore = page.$2 && page.$1.isNotEmpty;
    } while (hasMore && results.length < notes.length);
    if (!mounted) return;
    if (revision != _revision) throw const RetryResource();
    setState(() {
      projects = folders;
      project = scope;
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
      if (widget.id != 'new') current = await api.readNote(widget.id!, project);
      if (!mounted) return;
      title.text = current?.title ?? '';
      body.text = current?.content ?? '';
      initialized = true;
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
    _revision++;
    appending = false;
    fetching = false;
    if (_queued) scheduleMicrotask(_drain);
  }

  Future<void> load({bool append = false}) async {
    _syncFailed = false;
    appending = append;
    fetching = true;
    final revision = _revision;
    final term = search.text.trim();
    try {
      final (rows, hasMore) = project == null && term.isEmpty && !append
          ? await widget.session.queries.fetch(Queries.notes)
          : await api.searchNotes(project, term, append ? notes.length : 0);
      if (!mounted || revision != _revision) return;
      appliedSearch = term;
      notes = append ? [...notes, ...rows] : rows;
      more = hasMore;
    } on Exception catch (e) {
      if (revision == _revision || (e is ApiException && e.unauthorized)) rethrow;
    }
  }

  void open(Note? note) {
    context.go(Routes.note(note?.id ?? 'new', note == null ? project : note.project, fromViewer: viewing));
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
    Widget scopePicker() => TRSelect<String>.controlled(
      label: l.scheduleScope,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: initialized && !busy,
      value: project ?? '',
      items: [
        TRSelectItem(value: '', label: l.notesGlobal),
        for (final p in projects) TRSelectItem(value: p.id, label: p.name),
      ],
      onValueChange: (v) {
        if (v == null || v == (project ?? '')) return;
        setState(() {
          project = v.isEmpty ? null : v;
          if (viewing) {
            _revision++;
            notes = [];
            more = false;
          }
        });
        if (viewing) _request();
      },
    );
    final hasScope = projects.isNotEmpty || project != null;
    return SettingsPage(
      searchBar: viewing
          ? SettingsSearch.live(
              controller: search,
              autofocus: widget.autofocus,
              placeholder: l.notesSearch,
              onChanged: (_) => _searchChanged(),
            )
          : null,
      pattern: editing
          ? Editing(
              label: context.l10n.commonSave,
              busy: busy && initialized,
              save: !initialized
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
          : Collection(
              secondary: [if (!viewing) viewerSearchAction(context, l.notesSearch, SettingsCategory.notes)],
              create: (label: l.notesNew, invoke: () => open(null)),
            ),
      leading: widget.leading,
      heading: editing
          ? SettingsHeading.secondary(widget.id == 'new' ? l.notesNew : l.notesSingle)
          : viewing
          ? SettingsHeading.secondary(l.manageNotes)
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
                TRTextField(label: context.l10n.notesName, controller: title, enabled: !busy),
              ],
            ),
            MarkdownDraft(
              controller: body,
              initiallyPreview: current != null,
              minLines: 8,
              placeholder: context.l10n.notesPlaceholder,
              enabled: !busy,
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
          viewerLink(context, l.manageNotes, SettingsCategory.notes),
        ] else if (viewing) ...[
          if (hasScope) ...[
            TRSettingsForm(children: [scopePicker()]),
          ],
          if (notes.isEmpty && busy && (!initialized || fetching))
            const LoadingRegion(
              child: LoadingRows(settings: true, description: true, trailing: Icon(LucideIcons.chevronRight)),
            ),
          if (notes.isEmpty && !busy && !_waiting && !_queued && error == null)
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
          if (notes.isNotEmpty)
            TRSettingsGroup(
              children: [
                for (final n in notes)
                  TRNavigationRow(
                    label: Text(n.title),
                    description: Text(
                      '${label(n.project)} · ${n.content}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onPressed: () => open(n),
                  ),
              ],
            ),
          if (appending)
            const LoadingRegion(child: LoadingRows(settings: true, description: true, widths: [.52, .36]))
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
