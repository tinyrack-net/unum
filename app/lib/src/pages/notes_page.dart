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
  const NotesPage({required this.session, this.leading, this.id, this.project, super.key});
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
    if (!editing) run(() => load(term: appliedSearch));
  }

  bool get editing => widget.id != null;
  @override
  bool get dirty =>
      initialized && (title.text != (current?.title ?? '') || body.text != (current?.content ?? ''));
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
    access = widget.session.queries.peek(Queries.noteAccess);
    projects = widget.session.queries.peek(Queries.projects) ?? [];
    final cached = widget.session.queries.peek(Queries.notes);
    if (!editing && widget.project == null && cached != null && access != null) {
      initialized = true;
      notes = cached.$1;
      more = cached.$2;
    }

    initialize();
    watchResources(widget.session, {'notes', 'projects', 'settings'}, _sync);
  }

  int _revision = 0;
  bool _changingAccess = false, _syncFailed = false;

  Future<void> _sync() async {
    if (busy) throw const RetryResource();
    // Never seed a draft from a different revision once its editor is mounted.
    if (editing) {
      if (initialized) return;
      await initialize();
      if (!initialized) throw const RetryResource();
      return;
    }
    final revision = _revision;
    try {
      await _readList(revision);
    } on ApiException catch (e) {
      if (mounted && !busy && revision == _revision && error == null) {
        setState(() {
          _syncFailed = true;
          error = e.message;
        });
      }
      rethrow;
    }
  }

  Future<void> _readList(int revision, {bool foreground = false}) async {
    void check() {
      if (!foreground && (busy || revision != _revision)) throw const RetryResource();
    }

    final folders = await widget.session.queries.fresh(Queries.projects);
    if (!mounted) return;
    check();
    final permission = await widget.session.queries.fresh(Queries.noteAccess);
    final scope = folders.any((p) => p.id == project) ? project : null;
    final results = <Note>[];
    bool hasMore;
    do {
      if (!mounted) return;
      check();
      final page = await api.searchNotes(scope, appliedSearch, results.length);
      results.addAll(page.$1);
      hasMore = page.$2 && page.$1.isNotEmpty;
    } while (hasMore && results.length < notes.length);
    if (!mounted) return;
    check();
    setState(() {
      projects = folders;
      project = scope;
      access = permission;
      notes = results;
      more = hasMore;
      initialized = true;
      _syncFailed = false;
      if (!_changingAccess) error = null;
    });
  }

  Future<void> initialize() => run(() async {
    project = widget.project;
    projects = await widget.session.queries.fetch(Queries.projects);
    if (editing) {
      if (widget.id != 'new') current = await api.readNote(widget.id!, project);
      if (!mounted) return;
      title.text = current?.title ?? '';
      body.text = current?.content ?? '';
      initialized = true;
      return;
    }
    access = await widget.session.queries.fetch(Queries.noteAccess);
    initialized = true;
    await load();
  });

  @override
  void dispose() {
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
  }

  Future<void> load({bool append = false, String? term}) async {
    _syncFailed = false;
    _changingAccess = false;
    if (!mounted) return;
    setState(() {
      appending = append;
      fetching = true;
    });
    term ??= append ? appliedSearch : search.text.trim();
    final (rows, hasMore) = project == null && term.isEmpty && !append
        ? await widget.session.queries.fetch(Queries.notes)
        : await api.searchNotes(project, term, append ? notes.length : 0);
    appliedSearch = term;
    notes = append ? [...notes, ...rows] : rows;
    more = hasMore;
  }

  void open(Note? note) => context.go(Routes.note(note?.id ?? 'new', note == null ? project : note.project));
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
    return SettingsPage(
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
              create: (label: context.l10n.notesNew, invoke: !initialized || busy ? null : () => open(null)),
            ),
      leading: widget.leading,
      title: Text(
        !editing
            ? context.l10n.notesTitle
            : widget.id == 'new'
            ? context.l10n.notesNew
            : context.l10n.notesSingle,
      ),
      error: error,
      retry: !initialized
          ? initialize
          : editing
          ? null
          : _syncFailed
          ? () => run(() => _readList(_revision, foreground: true))
          : () => run(load),
      children: [
        if (editing && (initialized || busy)) ...[
          TRText(
            '${label(scope)} · ${context.l10n.notesMarkdown}',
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
              children: [TRTextField(label: context.l10n.notesName, controller: title, enabled: !busy)],
            ),
            MarkdownDraft(
              controller: body,
              initiallyPreview: current != null,
              minLines: 8,
              placeholder: context.l10n.notesPlaceholder,
              enabled: !busy,
            ),
          ],
        ] else if (!editing && (initialized || busy)) ...[
          TRSettingsForm(
            children: [
              if (!initialized && busy)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.notesAccess),
                  description: const LoadingLine(.4),
                )
              else if (initialized)
                TRSelect<String>.controlled(
                  label: context.l10n.notesAccess,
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
                        _changingAccess = true;
                        await api.setNoteAccess(v);
                        _changingAccess = false;
                        access = v;
                      });
                    }
                  },
                ),
            ],
          ),
          TRText(context.l10n.notesAccessHint, color: TRTextColor.muted, variant: TRTextVariant.bodySm),
          TRNavigationSection(
            label: Semantics(header: true, child: Text(context.l10n.notesSaved)),
            child: TRSettingsForm(
              children: [
                if (projects.isNotEmpty || project != null)
                  TRSelect<String>.controlled(
                    label: context.l10n.scheduleScope,
                    presentation: TRSelectPresentation.adaptive(context),
                    enabled: initialized && !busy,
                    value: project ?? '',
                    items: [
                      TRSelectItem(value: '', label: context.l10n.notesGlobal),
                      for (final p in projects) TRSelectItem(value: p.id, label: p.name),
                    ],
                    onValueChange: (v) {
                      if (v != null && v != (project ?? "")) {
                        run(() async {
                          project = v.isEmpty ? null : v;
                          notes = [];
                          more = false;
                          await load();
                        });
                      }
                    },
                  ),
                SettingsSearch.remote(
                  placeholder: context.l10n.notesSearch,
                  controller: search,
                  applied: appliedSearch,
                  enabled: initialized && !busy,
                  submit: () => run(load),
                ),
              ],
            ),
          ),
          TRText(context.l10n.notesScopeHint, color: TRTextColor.muted, variant: TRTextVariant.bodySm),
          if (notes.isEmpty && busy && (!initialized || fetching))
            const LoadingRegion(
              child: LoadingRows(settings: true, description: true, trailing: Icon(LucideIcons.chevronRight)),
            ),
          if (notes.isEmpty && !busy && error == null)
            SettingsEmptyState.action(
              context.l10n.notesEmpty,
              description: appliedSearch.isEmpty ? context.l10n.notesNew : context.l10n.filesClear,
              onPressed: () {
                if (appliedSearch.isEmpty) {
                  open(null);
                } else {
                  search.clear();
                  run(load);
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
                      onPressed: busy ? null : () => run(() => load(append: true)),
                      child: Text(context.l10n.commonLoadMore),
                    ),
            ),
        ],
      ],
    );
  }
}
