import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart' show confirmDiscard;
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

class _NotesPageState extends State<NotesPage> with ReloadOnReturn {
  @override
  void reload() {
    if (!editing) run(load);
  }

  bool get editing => widget.id != null;
  bool get dirty =>
      initialized && (title.text != (current?.title ?? '') || body.text != (current?.content ?? ''));
  Future<bool> _leave() async {
    if (busy && initialized) return false;
    return !dirty || await confirmDiscard(context);
  }

  void _finish() {
    if (!mounted) return;
    if (widget.session.confirmNoteExit == _leave) widget.session.confirmNoteExit = null;
    if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
  }

  late final api = widget.session.api;
  final search = TextEditingController(), title = TextEditingController(), body = TextEditingController();
  List<Project> projects = [];
  List<Note> notes = [];
  String? access, project, error;
  String appliedSearch = '';
  bool busy = false, more = false;
  Note? current;
  bool initialized = false, appending = false, fetching = false;
  @override
  void initState() {
    super.initState();
    if (editing) widget.session.confirmNoteExit = _leave;
    access = widget.session.queries.peek(Queries.noteAccess);
    projects = widget.session.queries.peek(Queries.projects) ?? [];
    final cached = widget.session.queries.peek(Queries.notes);
    if (!editing && widget.project == null && cached != null && access != null) {
      initialized = true;
      notes = cached.$1;
      more = cached.$2;
    }

    initialize();
  }

  void initialize() {
    run(() async {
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
  }

  @override
  void dispose() {
    if (editing && widget.session.confirmNoteExit == _leave) widget.session.confirmNoteExit = null;
    search.dispose();
    title.dispose();
    body.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else {
        error = e.message;
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          appending = false;
          fetching = false;
        });
      }
    }
  }

  Future<void> load({bool append = false}) async {
    if (!mounted) return;
    setState(() {
      appending = append;
      fetching = true;
    });
    final term = append ? appliedSearch : search.text.trim();
    final (rows, hasMore) = project == null && term.isEmpty && !append
        ? await widget.session.queries.fetch(Queries.notes)
        : await api.searchNotes(project, term, append ? notes.length : 0);
    appliedSearch = term;
    notes = append ? [...notes, ...rows] : rows;
    more = hasMore;
  }

  void open(Note? note) => context.go(Routes.note(note?.id ?? 'new', note == null ? project : note.project));
  Future<void> remove(Note note) async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.notesDelete),
        description: Text(context.l10n.commonIrreversible),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDelete),
          ),
        ],
      ),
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
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(
          !editing
              ? context.l10n.notesTitle
              : widget.id == 'new'
              ? context.l10n.notesNew
              : context.l10n.notesSingle,
        ),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          if (editing) ...[
            if (current != null)
              TRPaneAction(
                iconOnly: true,
                icon: LucideIcons.trash2,
                label: context.l10n.commonDelete,
                onPressed: busy ? null : () => remove(current!),
              ),
            TRPaneAction(
              label: context.l10n.commonSave,
              intent: TRIntent.primary,
              onPressed: busy || !initialized
                  ? null
                  : () => run(() async {
                      await api.saveNote(scope, current, title.text, body.text);
                      _finish();
                    }),
            ),
          ] else
            TRPaneAction(
              intent: TRIntent.primary,
              icon: LucideIcons.plus,
              label: context.l10n.notesNew,
              onPressed: !initialized || busy ? null : () => open(null),
            ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (!initialized && error != null)
          TRButton(onPressed: initialize, child: Text(context.l10n.routerRetry)),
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
                  LoadingField(label: context.l10n.notesName),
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
                        await api.setNoteAccess(v);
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
                TRTextField(
                  placeholder: context.l10n.notesSearch,
                  onChanged: (_) => setState(() {}),
                  enabled: initialized && !busy,
                  controller: search,
                  trailingAction: appliedSearch.isNotEmpty && appliedSearch == search.text.trim()
                      ? TRFieldAction(
                          label: context.l10n.filesClear,
                          icon: LucideIcons.x,
                          onPressed: () {
                            search.clear();
                            run(load);
                          },
                        )
                      : TRFieldAction(
                          label: context.l10n.commonSearch,
                          icon: LucideIcons.search,
                          onPressed: () => run(load),
                        ),
                  onEditingComplete: search.clearComposing,
                  onSubmitted: (_) => run(load),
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
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(context.l10n.notesEmpty),
                  description: Text(appliedSearch.isEmpty ? context.l10n.notesNew : context.l10n.filesClear),
                  onPressed: () {
                    if (appliedSearch.isEmpty) {
                      open(null);
                    } else {
                      search.clear();
                      run(load);
                    }
                  },
                ),
              ],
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
          else if (more && search.text.trim() == appliedSearch)
            TRButton(
              onPressed: busy ? null : () => run(() => load(append: true)),
              child: Text(context.l10n.commonLoadMore),
            ),
        ],
      ],
    );
  }
}
