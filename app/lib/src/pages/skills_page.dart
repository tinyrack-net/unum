import 'package:file_selector/file_selector.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../session.dart';
import '../widgets.dart';

Future<void> _guard(
  BuildContext context,
  AppSession session,
  void Function(String) onError,
  Future<void> Function() f,
) async {
  try {
    await f();
  } on ApiException catch (e) {
    if (e.unauthorized) {
      await session.unauthorized();
      return;
    }
    onError(e.message);
  }
}

/// Settings → Skills: what the assistant may do with skills (top) and the
/// skills themselves (below).
class SkillsSettings extends StatefulWidget {
  const SkillsSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<SkillsSettings> createState() => _SkillsSettingsState();
}

class _SkillsSettingsState extends State<SkillsSettings> {
  late final CoreApi _api = widget.session.api;
  List<SkillSummary>? _skills;
  String? _access;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  Future<void> _load() => _guard(context, widget.session, _fail, () async {
    final skills = await _api.skills();
    final access = await _api.skillAccess();
    if (mounted) {
      setState(() {
        _skills = skills;
        _access = access;
        _error = null;
      });
    }
  });

  Future<void> _setAccess(String access) => _guard(context, widget.session, _fail, () async {
    setState(() => _access = access);
    await _api.setSkillAccess(access);
  });

  Future<void> _toggle(SkillSummary s, bool enabled) => _guard(context, widget.session, _fail, () async {
    await _api.setSkillEnabled(s.id, enabled);
    await _load();
  });

  Future<void> _import() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Skill (zip)', extensions: ['zip'], mimeTypes: ['application/zip']),
      ],
    );
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    await _guard(context, widget.session, _fail, () async {
      final s = await _api.importSkill(bytes);
      await _load();
      if (mounted) snack(context, 'Imported ${s.summary.name}.');
    });
  }

  @override
  Widget build(BuildContext context) {
    final skills = _skills;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Skills'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRButton(
            appearance: TRAppearance.outline,
            leading: const Icon(LucideIcons.upload),
            onPressed: _import,
            child: const Text('Import'),
          ),
          TRButton(
            intent: TRIntent.primary,
            leading: const Icon(LucideIcons.plus),
            onPressed: () => context.go(Routes.skill('new')),
            child: const Text('New skill'),
          ),
        ],
      ),
      children: [
        const TRText(
          'Saved procedures the assistant follows for recurring tasks. A skill is instructions plus files '
          '(scripts, templates) that run in an environment.',
          color: TRTextColor.muted,
        ),
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Assistant access',
          description: 'Whether the assistant can save new skills or change existing ones.',
          child: _access == null
              ? const Center(child: TRSpinner())
              : TRRadioGroup(
                  value: _access,
                  onValueChange: _setAccess,
                  children: const [
                    TRRadio(value: 'read', label: _Choice('Use skills only', 'You manage skills here.')),
                    TRRadio(
                      value: 'read_write',
                      label: _Choice(
                        'Use and manage skills',
                        'The assistant may save what it learns as a skill, change and delete skills.',
                      ),
                    ),
                  ],
                ),
        ),
        Section(
          title: 'Skills',
          description: 'Turned-off skills are kept but the assistant does not see them.',
          child: skills == null
              ? const Center(child: TRSpinner())
              : skills.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: TRSpacing.medium),
                  child: TRText(
                    'No skills yet. Create one or import a zip with a SKILL.md.',
                    color: TRTextColor.muted,
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, s) in skills.indexed) ...[
                      if (i > 0) const TRSeparator(),
                      _SkillRow(
                        skill: s,
                        onOpen: () => context.go(Routes.skill(s.id)),
                        onToggle: (v) => _toggle(s, v),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

class _Choice extends StatelessWidget {
  const _Choice(this.title, this.description);

  final String title;
  final String description;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: TRSpacing.extraSmall,
    children: [
      TRText(title),
      TRText(description, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
    ],
  );
}

class _SkillRow extends StatelessWidget {
  const _SkillRow({required this.skill, required this.onOpen, required this.onToggle});

  final SkillSummary skill;
  final VoidCallback onOpen;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final s = skill;
    final meta = [
      if (s.files.isNotEmpty) '${s.files.length} file${s.files.length == 1 ? '' : 's'}',
      if (s.source == 'system') 'System · Read only',
      if (s.source == 'agent') 'saved by the assistant',
    ].join(' · ');
    // The switch is the row's trailing control, so it shares the row's
    // hover and focus surface and lines up with the chevron-free rows.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.extraSmall),
      child: TRNavigationRow(
        leading: const Icon(LucideIcons.bookOpenText),
        label: Text(s.name),
        description: Text(meta.isEmpty ? s.description : '${s.description} · $meta'),
        disclosure: false,
        onPressed: onOpen,
        trailing: s.source == 'system'
            ? const Icon(LucideIcons.lockKeyhole)
            : TRSwitch(checked: s.enabled, onCheckedChange: onToggle, semanticLabel: 'Use ${s.name}'),
      ),
    );
  }
}

/// `/settings/skills/<id>` (or `new`): edit a skill's name, description,
/// instructions and files.
class SkillEditor extends StatefulWidget {
  const SkillEditor({required this.session, required this.id, this.leading, super.key});

  final AppSession session;

  /// `new` for a new skill.
  final String id;
  final Widget? leading;

  @override
  State<SkillEditor> createState() => _SkillEditorState();
}

class _SkillEditorState extends State<SkillEditor> {
  late final CoreApi _api = widget.session.api;
  final _name = TextEditingController();
  final _description = TextEditingController();
  final _body = TextEditingController();
  final _files = <(TextEditingController, TextEditingController)>[];
  bool _system = false;
  bool _enabled = true;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  bool get _isNew => widget.id == 'new';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [
      _name,
      _description,
      _body,
      for (final (a, b) in _files) ...[a, b],
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  Future<void> _load() async {
    if (_isNew) {
      setState(() => _loading = false);
      return;
    }
    await _guard(context, widget.session, _fail, () async {
      final s = await _api.skill(widget.id);
      if (!mounted) return;
      setState(() {
        _name.text = s.summary.name;
        _description.text = s.summary.description;
        _body.text = s.body;
        _system = s.summary.source == 'system';
        _enabled = s.summary.enabled;
        for (final f in s.files) {
          _files.add((TextEditingController(text: f.path), TextEditingController(text: f.content)));
        }
      });
    });
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    await _guard(context, widget.session, _fail, () async {
      final saved = await _api.saveSkill(
        id: _isNew ? null : widget.id,
        name: _name.text,
        description: _description.text,
        body: _body.text,
        enabled: _enabled,
        files: [for (final (p, c) in _files) SkillFileData(path: p.text, content: c.text)],
      );
      if (!mounted) return;
      snack(context, 'Saved ${saved.summary.name}.');
      if (_isNew) context.go(Routes.skill(saved.summary.id));
    });
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _delete() async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text('Delete ${_name.text}?'),
        description: const Text('The skill and its files are deleted. This cannot be undone.'),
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
    if (ok != true || !mounted) return;
    await _guard(context, widget.session, _fail, () async {
      await _api.deleteSkill(widget.id);
      if (mounted) context.go(Routes.skills);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_system) {
      return PageBody(
        header: TRPaneHeader(leading: widget.leading, title: Text(_name.text), contentMaxWidth: pageMaxWidth),
        children: [
          Section(
            title: 'System skill · Read only',
            description: _description.text,
            child: SelectableText(_body.text),
          ),
        ],
      );
    }
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(_isNew ? 'New skill' : (_name.text.isEmpty ? 'Skill' : _name.text)),
        contentMaxWidth: pageMaxWidth,
        actions: [
          if (!_isNew && !_loading)
            TRIconButton(
              appearance: TRAppearance.ghost,
              label: 'Delete skill',
              icon: const Icon(LucideIcons.trash2),
              onPressed: _delete,
            ),
          TRButton(
            intent: TRIntent.primary,
            loading: _saving,
            onPressed: _loading || _saving ? null : _save,
            child: const Text('Save'),
          ),
        ],
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        if (_loading)
          const Center(child: TRSpinner())
        else ...[
          Section(
            title: 'About',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.large,
              children: [
                TRTextField(
                  label: 'Name',
                  controller: _name,
                  placeholder: 'pdf-report',
                  helperText: 'Lowercase letters, digits and dashes.',
                ),
                TRTextField(
                  label: 'When to use it',
                  controller: _description,
                  placeholder: 'Use when the user asks for a PDF report of …',
                  helperText: 'The assistant picks skills by this line.',
                ),
                Row(
                  spacing: TRSpacing.medium,
                  children: [
                    TRSwitch(
                      checked: _enabled,
                      onCheckedChange: (v) => setState(() => _enabled = v),
                      semanticLabel: 'Use this skill',
                    ),
                    const TRText('Use this skill'),
                  ],
                ),
              ],
            ),
          ),
          Section(
            title: 'Instructions',
            description: 'Markdown. The assistant reads this before following the skill.',
            child: TRTextarea(controller: _body, minLines: 10, placeholder: '# Steps\n1. …'),
          ),
          Section(
            title: 'Files',
            description: 'Scripts and templates the instructions refer to. The assistant copies them into an environment to run them.',
            footer: [
              TRButton(
                appearance: TRAppearance.outline,
                leading: const Icon(LucideIcons.filePlus),
                onPressed: () =>
                    setState(() => _files.add((TextEditingController(), TextEditingController()))),
                child: const Text('Add file'),
              ),
            ],
            child: _files.isEmpty
                ? const TRText('No files.', color: TRTextColor.muted)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: TRSpacing.large,
                    children: [
                      for (final (i, (path, content)) in _files.indexed)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: TRSpacing.small,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              spacing: TRSpacing.small,
                              children: [
                                Expanded(
                                  child: TRTextField(
                                    label: 'Path',
                                    controller: path,
                                    placeholder: 'scripts/run.py',
                                  ),
                                ),
                                TRIconButton(
                                  appearance: TRAppearance.ghost,
                                  label: 'Remove file',
                                  icon: const Icon(LucideIcons.x),
                                  onPressed: () => setState(() {
                                    final (a, b) = _files.removeAt(i);
                                    a.dispose();
                                    b.dispose();
                                  }),
                                ),
                              ],
                            ),
                            TRTextarea(controller: content, minLines: 6),
                          ],
                        ),
                    ],
                  ),
          ),
        ],
      ],
    );
  }
}
