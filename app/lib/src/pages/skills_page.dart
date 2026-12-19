import 'package:unum_app/src/l10n/localization.dart';
import 'package:file_selector/file_selector.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import 'markdown_draft.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../loading.dart';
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

class _SkillsSettingsState extends State<SkillsSettings> with ReloadOnReturn {
  @override
  void reload() => _load();
  late final CoreApi _api = widget.session.api;
  List<SkillSummary>? _skills;
  String? _access;
  bool _changingAccess = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _skills = widget.session.queries.peek(Queries.skills);
    _access = widget.session.queries.peek(Queries.skillAccess);
    _load();
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    await Future.wait([
      _guard(context, widget.session, _fail, () async {
        final rows = await widget.session.queries.fetch(Queries.skills);
        if (mounted) setState(() => _skills = rows);
      }),
      _guard(context, widget.session, _fail, () async {
        final access = await widget.session.queries.fetch(Queries.skillAccess);
        if (mounted) setState(() => _access = access);
      }),
    ]);
  }

  Future<void> _setAccess(String access) => _guard(context, widget.session, _fail, () async {
    if (_changingAccess) return;
    setState(() => _changingAccess = true);
    try {
      await _api.setSkillAccess(access);
      if (mounted) setState(() => _access = access);
    } finally {
      if (mounted) setState(() => _changingAccess = false);
    }
  });

  Future<void> _toggle(SkillSummary s, bool enabled) => _guard(context, widget.session, _fail, () async {
    await _api.setSkillEnabled(s.id, enabled);
    await _load();
  });

  Future<void> _import() async {
    final file = await openFile(
      acceptedTypeGroups: [
        XTypeGroup(label: context.l10n.skillsSkillZip, extensions: ['zip'], mimeTypes: ['application/zip']),
      ],
    );
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    await _guard(context, widget.session, _fail, () async {
      final s = await _api.importSkill(bytes);
      await _load();
      if (mounted) snack(context, context.l10n.skillsImported(s.summary.name.toString()));
    });
  }

  @override
  Widget build(BuildContext context) {
    final skills = _skills;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsSkills),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            icon: LucideIcons.upload,
            onPressed: widget.session.isDemo ? null : _import,
            label: context.l10n.skillsImport,
          ),
          TRPaneAction(
            intent: TRIntent.primary,
            icon: LucideIcons.plus,
            onPressed: () => context.go(Routes.skill('new')),
            label: context.l10n.skillsNewSkill,
          ),
        ],
      ),
      children: [
        TRText(context.l10n.skillsIntroduction, color: TRTextColor.muted),
        if (_error != null) ...[
          ErrorAlert(_error!),
          TRButton(onPressed: _load, child: Text(context.l10n.routerRetry)),
        ],
        Section(
          title: context.l10n.skillsLetUnumManageSkills,
          description: context.l10n.skillsCreateUpdateOrDeleteSkillsYourApproval,
          trailing: _access == null
              ? _error == null
                    ? const LoadingRegion(child: loadingSwitch)
                    : const SizedBox.shrink()
              : TRSwitch(
                  semanticLabel: context.l10n.skillsLetUnumManageSkills,
                  checked: _access == 'read_write',
                  disabled: _changingAccess,
                  onCheckedChange: (v) => _setAccess(v ? 'read_write' : 'read'),
                ),
        ),
        Section.list(
          navigation: skills == null || skills.isNotEmpty,
          title: context.l10n.settingsSkills,
          description: context.l10n.skillsTurnedOffSkillsAreKeptButThe,
          children: [
            if (skills == null) ...[
              if (_error == null)
                const LoadingRegion(
                  child: LoadingRows(
                    divided: true,
                    widths: [.56, .42, .64],
                    leading: Icon(LucideIcons.bookOpenText),
                    description: true,
                    trailing: loadingSwitch,
                  ),
                ),
            ] else if (skills.isEmpty)
              TRText(context.l10n.skillsNoSkillsYetCreateOneOrImport, color: TRTextColor.muted)
            else
              for (final s in skills)
                _SkillRow(
                  skill: s,
                  onOpen: () => context.go(Routes.skill(s.id)),
                  onToggle: (v) => _toggle(s, v),
                ),
          ],
        ),
      ],
    );
  }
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
      if (s.files.isNotEmpty) context.l10n.skillsFileCount(s.files.length),
      if (s.source == 'system') context.l10n.skillsSystemReadOnly,
      if (s.source == 'agent') context.l10n.skillsSavedByUnum,
    ].join(' · ');
    // The switch is the row's trailing control, so it shares the row's
    // hover and focus surface and lines up with the chevron-free rows.
    return TRNavigationRow(
      leading: const Icon(LucideIcons.bookOpenText),
      label: Text(s.name),
      description: Text(meta.isEmpty ? s.description : '${s.description} · $meta'),
      disclosure: false,
      onPressed: onOpen,
      trailing: s.source == 'system'
          ? const Icon(LucideIcons.lockKeyhole)
          : TRSwitch(
              checked: s.enabled,
              onCheckedChange: onToggle,
              semanticLabel: context.l10n.commonUse(s.name.toString()),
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
  int _selected = 0;
  String? _revision;

  List<TRTreeNavItem<String>> _documents(String prefix, List<int> indices) {
    final groups = <String, List<int>>{};
    final leaves = <TRTreeNavItem<String>>[];
    for (final index in indices) {
      final relative = _files[index].$1.text.substring(prefix.length);
      final slash = relative.indexOf('/');
      if (slash >= 0 && prefix.split('/').length <= 8) {
        final folder = relative.substring(0, slash + 1);
        groups.putIfAbsent(folder, () => []).add(index);
      } else {
        leaves.add(
          TRTreeNavLeaf(
            value: 'file:$index',
            label: Text(relative.isEmpty ? context.l10n.skillsPath : relative),
            leading: const Icon(LucideIcons.fileText),
          ),
        );
      }
    }
    return [
      for (final entry in groups.entries)
        TRTreeNavGroup(
          value: 'dir:$prefix${entry.key}',
          label: Text(entry.key),
          leading: const Icon(LucideIcons.folder),
          initiallyExpanded: true,
          children: _documents(prefix + entry.key, entry.value),
        ),
      ...leaves,
    ];
  }

  bool _system = false;
  bool _enabled = true;
  bool _loading = true, _loadFailed = false;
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
    if (_loadFailed) {
      setState(() {
        _loadFailed = false;
        _loading = true;
        _error = null;
      });
    }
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
        _revision = s.summary.revision;
        _system = s.summary.source == 'system';
        _enabled = s.summary.enabled;
        for (final f in s.files) {
          _files.add((TextEditingController(text: f.path), TextEditingController(text: f.content)));
        }
      });
    });
    if (mounted) {
      setState(() {
        _loading = false;
        _loadFailed = _error != null;
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    await _guard(context, widget.session, _fail, () async {
      final saved = await _api.saveSkill(
        revision: _revision,
        id: _isNew ? null : widget.id,
        name: _name.text,
        description: _description.text,
        body: _body.text,
        enabled: _enabled,
        files: [for (final (p, c) in _files) SkillFileData(path: p.text, content: c.text)],
      );
      if (!mounted || !ModalRoute.of(context)!.isCurrent) return;
      _revision = saved.summary.revision;
      snack(context, context.l10n.skillsSaved(saved.summary.name.toString()));
      if (_isNew) context.go(Routes.skill(saved.summary.id));
    });
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _delete() async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.commonDeletePrompt(_name.text.toString())),
        description: Text(context.l10n.skillsTheSkillAndItsFilesAreDeleted),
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
    if (ok != true || !mounted) return;
    await _guard(context, widget.session, _fail, () async {
      await _api.deleteSkill(widget.id);
      if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_system) {
      return PageBody(
        header: TRPaneHeader(leading: widget.leading, title: Text(_name.text), contentMaxWidth: pageMaxWidth),
        children: [
          Section(
            title: context.l10n.skillsSystemSkillReadOnly,
            description: _description.text,
            child: SelectionArea(child: ChatMarkdown(_body.text)),
          ),
        ],
      );
    }
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(
          _isNew ? context.l10n.skillsNewSkill : (_name.text.isEmpty ? context.l10n.skillsSkill : _name.text),
        ),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          if (!_isNew && !_loading && !_loadFailed)
            TRPaneAction(
              iconOnly: true,
              label: context.l10n.requestDeleteSkill,
              icon: LucideIcons.trash2,
              onPressed: _delete,
            ),
          TRPaneAction(
            intent: TRIntent.primary,
            loading: _saving,
            onPressed: _loading || _loadFailed || _saving ? null : _save,
            label: context.l10n.commonSave,
          ),
        ],
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        if (_loadFailed)
          TRButton(onPressed: _load, child: Text(context.l10n.routerRetry))
        else if (_loading) ...[
          Section(
            title: context.l10n.skillsAbout,
            child: LoadingRegion(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.large,
                children: [
                  LoadingField(label: context.l10n.commonName),
                  LoadingField(label: context.l10n.skillsWhenToUseIt),
                  Row(
                    spacing: TRSpacing.medium,
                    children: [
                      Expanded(child: TRText(context.l10n.skillsUseThisSkill)),
                      loadingSwitch,
                    ],
                  ),
                ],
              ),
            ),
          ),
          Section(
            title: context.l10n.skillsInstructions,
            description: context.l10n.skillsMarkdownHint,
            child: const LoadingRegion(child: LoadingField(lines: 10)),
          ),
          Section(
            title: context.l10n.settingsFiles,
            description: context.l10n.skillsScriptsAndTemplatesTheInstructionsReferTo,
            child: const LoadingRegion(child: LoadingRows()),
          ),
        ] else ...[
          Section(
            title: context.l10n.skillsAbout,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.large,
              children: [
                TRTextField(
                  label: context.l10n.commonName,
                  controller: _name,
                  placeholder: 'pdf-report',
                  helperText: context.l10n.skillsLowercaseLettersDigitsAndDashes,
                ),
                TRTextField(
                  label: context.l10n.skillsWhenToUseIt,
                  controller: _description,
                  placeholder: context.l10n.skillsUseWhenTheUserAsksForA,
                  helperText: context.l10n.skillsSelectionHint,
                ),
                Row(
                  spacing: TRSpacing.medium,
                  children: [
                    Expanded(child: TRText(context.l10n.skillsUseThisSkill)),
                    TRSwitch(
                      checked: _enabled,
                      onCheckedChange: (v) => setState(() => _enabled = v),
                      semanticLabel: context.l10n.skillsUseThisSkill,
                    ),
                  ],
                ),
              ],
            ),
          ),
          Section(
            title: context.l10n.skillsInstructions,
            description: context.l10n.skillsMarkdownHint,
            child: MarkdownDraft(
              controller: _body,
              initiallyPreview: !_isNew,
              minLines: 10,
              placeholder: context.l10n.skillsSteps,
            ),
          ),
          Section(
            title: context.l10n.settingsFiles,
            description: context.l10n.skillsScriptsAndTemplatesTheInstructionsReferTo,
            footer: [
              TRButton(
                appearance: TRAppearance.outline,
                leading: const Icon(LucideIcons.filePlus),
                onPressed: () => setState(() {
                  _selected = _files.length;
                  _files.add((TextEditingController(), TextEditingController()));
                }),
                child: Text(context.l10n.skillsAddFile),
              ),
            ],
            child: _files.isEmpty
                ? TRText(context.l10n.skillsNoFiles, color: TRTextColor.muted)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: TRSpacing.large,
                    children: [
                      TRTreeNav<String>.controlled(
                        // Re-open the selected branch when a path is moved or created.
                        key: ValueKey((_files[_selected].$1.text.split('/')..removeLast()).join('/')),
                        items: _documents('', List.generate(_files.length, (i) => i)),
                        value: 'file:$_selected',
                        onValueChange: (value) {
                          if (value != null && value.startsWith('file:')) {
                            setState(() => _selected = int.parse(value.substring(5)));
                          }
                        },
                      ),
                      for (final (i, (path, content)) in _files.indexed)
                        if (i == _selected)
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            key: ObjectKey(content),
                            spacing: TRSpacing.small,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                spacing: TRSpacing.small,
                                children: [
                                  Expanded(
                                    child: TRTextField(
                                      label: context.l10n.skillsPath,
                                      controller: path,
                                      onChanged: (_) => setState(() {}),
                                      placeholder: 'references/guide.md',
                                    ),
                                  ),
                                  TRIconButton(
                                    appearance: TRAppearance.ghost,
                                    label: context.l10n.skillsRemoveFile,
                                    icon: const Icon(LucideIcons.x),
                                    onPressed: () => setState(() {
                                      final (a, b) = _files.removeAt(i);
                                      _selected = 0;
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
