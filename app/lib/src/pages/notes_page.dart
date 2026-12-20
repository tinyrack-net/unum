import '../queries.dart';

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

class _NotesPageState extends State<NotesPage> with ReloadOnReturn {
  @override
  void reload() {
    if (!editing) run(load);
  }

  bool get editing => widget.id != null;
  void close() {
    if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
  }

  late final api = widget.session.api;
  final search = TextEditingController(), title = TextEditingController(), body = TextEditingController();
  List<Project> projects = [];
  List<Note> notes = [];
  String? access, project, error;
  bool busy = false, more = false;
  Note? current;
  bool initialized = false, appending = false, fetching = false;
  @override
  void initState() {
    super.initState();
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
    final (rows, hasMore) = project == null && search.text.isEmpty && !append
        ? await widget.session.queries.fetch(Queries.notes)
        : await api.searchNotes(project, search.text, append ? notes.length : 0);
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
        close();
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
        title: Text(editing ? context.l10n.notesSingle : context.l10n.notesTitle),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          if (!editing)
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
        if (editing && !initialized && busy)
          Section(
            title: label(project),
            description: context.l10n.notesMarkdown,
            child: LoadingRegion(
              child: Column(
                spacing: TRSpacing.large,
                children: [
                  LoadingField(label: context.l10n.notesName),
                  const LoadingField(lines: 8),
                  const LoadingLine(.36),
                ],
              ),
            ),
          )
        else if (editing && initialized)
          Section(
            title: label(scope),
            description: context.l10n.notesMarkdown,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.large,
              children: [
                TRTextField(label: context.l10n.notesName, controller: title),
                MarkdownDraft(
                  controller: body,
                  initiallyPreview: current != null,
                  minLines: 8,
                  placeholder: context.l10n.notesPlaceholder,
                ),
                Wrap(
                  spacing: TRSpacing.small,
                  runSpacing: TRSpacing.small,
                  children: [
                    TRButton(
                      intent: TRIntent.primary,
                      onPressed: busy
                          ? null
                          : () => run(() async {
                              await api.saveNote(scope, current, title.text, body.text);
                              close();
                            }),
                      child: Text(context.l10n.commonSave),
                    ),
                    TRButton(onPressed: busy ? null : close, child: Text(context.l10n.commonCancel)),
                    if (current != null)
                      TRButton(
                        intent: TRIntent.danger,
                        appearance: TRAppearance.ghost,
                        onPressed: busy ? null : () => remove(current!),
                        child: Text(context.l10n.commonDelete),
                      ),
                  ],
                ),
              ],
            ),
          )
        else if (!editing) ...[
          TRNavigationSection(
            label: Semantics(header: true, child: Text(context.l10n.notesAccess)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.small,
              children: [
                TRText(context.l10n.notesAccessHint, color: TRTextColor.muted),
                !initialized
                    ? (error == null ? const LoadingRegion(child: LoadingField()) : const SizedBox.shrink())
                    : TRSelect<String>.controlled(
                        presentation: TRSelectPresentation.adaptive(context),
                        enabled: !busy,
                        value: access,
                        items: [
                          TRSelectItem(value: 'off', label: context.l10n.mcpOff),
                          TRSelectItem(value: 'read', label: context.l10n.commonReadOnly),
                          TRSelectItem(value: 'read_write', label: context.l10n.environmentsReadWrite),
                        ],
                        onValueChange: (v) {
                          if (v != null) {
                            run(() async {
                              await api.setNoteAccess(v);
                              access = v;
                            });
                          }
                        },
                      ),
              ],
            ),
          ),
          TRNavigationSection(
            label: Semantics(header: true, child: Text(context.l10n.notesSaved)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.medium,
              children: [
                TRText(context.l10n.notesScopeHint, color: TRTextColor.muted),
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  enabled: initialized && !busy,
                  value: project ?? '',
                  items: [
                    TRSelectItem(value: '', label: context.l10n.notesGlobal),
                    for (final p in projects) TRSelectItem(value: p.id, label: p.name),
                  ],
                  onValueChange: (v) {
                    if (v != null) {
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
                  label: context.l10n.notesSearch,
                  controller: search,
                  trailingAction: TRFieldAction(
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
          if (notes.isEmpty && busy && (!initialized || fetching))
            const LoadingRegion(
              child: LoadingRows(settings: true, description: true, trailing: Icon(LucideIcons.chevronRight)),
            ),
          if (notes.isEmpty && !busy && error == null)
            TRText(context.l10n.notesEmpty, color: TRTextColor.muted),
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
            TRButton(
              onPressed: busy ? null : () => run(() => load(append: true)),
              child: Text(context.l10n.commonLoadMore),
            ),
        ],
      ],
    );
  }
}
