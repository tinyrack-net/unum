import 'package:agent_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

class NotesPage extends StatefulWidget {
  const NotesPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage> {
  late final api = widget.session.api;
  final search = TextEditingController(), title = TextEditingController(), body = TextEditingController();
  List<Project> projects = [];
  List<Note> notes = [];
  String? access, project, error;
  bool busy = false, editing = false, more = false;
  Note? current;
  @override
  void initState() {
    super.initState();
    run(() async {
      access = await api.noteAccess();
      projects = await api.projects();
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
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load({bool append = false}) async {
    final (rows, hasMore) = await api.searchNotes(project, search.text, append ? notes.length : 0);
    notes = append ? [...notes, ...rows] : rows;
    more = hasMore;
  }

  void open(Note? note) => run(() async {
    current = note == null ? null : await api.readNote(note);
    if (!mounted) return;
    title.text = current?.title ?? '';
    body.text = current?.content ?? '';
    editing = true;
  });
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
        editing = false;
        await load();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = current == null ? project : current!.project;
    String label(String? id) =>
        id == null ? context.l10n.notesGlobal : projects.firstWhere((p) => p.id == id).name;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(editing ? context.l10n.notesSingle : context.l10n.notesTitle),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (busy) const Center(child: TRSpinner()),
        if (editing)
          Section(
            title: label(scope),
            description: context.l10n.notesMarkdown,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.large,
              children: [
                TRTextField(label: context.l10n.notesName, controller: title),
                TRTextarea(controller: body, minLines: 8, placeholder: context.l10n.notesPlaceholder),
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
                              editing = false;
                              await load();
                            }),
                      child: Text(context.l10n.commonSave),
                    ),
                    TRButton(
                      onPressed: busy
                          ? null
                          : () => setState(() {
                              editing = false;
                              error = null;
                            }),
                      child: Text(context.l10n.commonCancel),
                    ),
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
        else ...[
          Section(
            title: context.l10n.notesAccess,
            description: context.l10n.notesAccessHint,
            child: TRSelect<String>.controlled(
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
          ),
          Section(
            title: context.l10n.notesSaved,
            description: context.l10n.notesScopeHint,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.medium,
              children: [
                TRSelect<String>.controlled(
                  enabled: !busy,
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
                  onSubmitted: (_) => run(load),
                ),
                Wrap(
                  spacing: TRSpacing.small,
                  runSpacing: TRSpacing.small,
                  children: [
                    TRButton(
                      onPressed: busy ? null : () => run(load),
                      child: Text(context.l10n.commonSearch),
                    ),
                    TRButton(
                      intent: TRIntent.primary,
                      onPressed: busy ? null : () => open(null),
                      child: Text(context.l10n.notesNew),
                    ),
                  ],
                ),
                if (notes.isEmpty && !busy) TRText(context.l10n.notesEmpty, color: TRTextColor.muted),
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
                if (more)
                  TRButton(
                    onPressed: busy ? null : () => run(() => load(append: true)),
                    child: Text(context.l10n.commonLoadMore),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
