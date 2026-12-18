import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

class FeaturesPage extends StatefulWidget {
  const FeaturesPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<FeaturesPage> createState() => _FeaturesPageState();
}

class _FeaturesPageState extends State<FeaturesPage> {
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
        title: const Text('Delete note?'),
        description: const Text('This cannot be undone.'),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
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
    String label(String? id) => id == null ? 'Global' : projects.firstWhere((p) => p.id == id).name;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(editing ? 'Note' : 'Features'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (busy) const Center(child: TRSpinner()),
        if (editing)
          Section(
            title: label(scope),
            description: 'Markdown · up to 32 KiB',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.large,
              children: [
                TRTextField(label: 'Title', controller: title),
                TRTextarea(controller: body, minLines: 8, placeholder: 'Write a note…'),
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
                      child: const Text('Save'),
                    ),
                    TRButton(
                      onPressed: busy
                          ? null
                          : () => setState(() {
                              editing = false;
                              error = null;
                            }),
                      child: const Text('Cancel'),
                    ),
                    if (current != null)
                      TRButton(
                        intent: TRIntent.danger,
                        appearance: TRAppearance.ghost,
                        onPressed: busy ? null : () => remove(current!),
                        child: const Text('Delete'),
                      ),
                  ],
                ),
              ],
            ),
          )
        else ...[
          Section(
            title: 'Notes access',
            description: 'Let AGENT look up notes when needed. Turning access off keeps your notes and does not affect MCP.',
            child: TRSelect<String>.controlled(
              enabled: !busy,
              value: access,
              items: const [
                TRSelectItem(value: 'off', label: 'Off'),
                TRSelectItem(value: 'read', label: 'Read only'),
                TRSelectItem(value: 'read_write', label: 'Read & write'),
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
            title: 'Saved notes',
            description:
                'Project chats can also read global notes. New notes are saved in the selected location.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.medium,
              children: [
                TRSelect<String>.controlled(
                  enabled: !busy,
                  value: project ?? '',
                  items: [
                    const TRSelectItem(value: '', label: 'Global'),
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
                TRTextField(label: 'Search notes', controller: search, onSubmitted: (_) => run(load)),
                Wrap(
                  spacing: TRSpacing.small,
                  runSpacing: TRSpacing.small,
                  children: [
                    TRButton(onPressed: busy ? null : () => run(load), child: const Text('Search')),
                    TRButton(
                      intent: TRIntent.primary,
                      onPressed: busy ? null : () => open(null),
                      child: const Text('New note'),
                    ),
                  ],
                ),
                if (notes.isEmpty && !busy) const TRText('No notes found.', color: TRTextColor.muted),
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
                    child: const Text('Load more'),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
