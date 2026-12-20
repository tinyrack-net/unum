import 'package:unum_app/src/l10n/localization.dart';

import '../live_resources.dart';
import '../settings_framework.dart';

import 'package:file_selector/file_selector.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';

import 'asset_documents.dart';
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
  } catch (e) {
    onError(e.toString());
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

class _SkillsSettingsState extends State<SkillsSettings> with ReloadOnReturn, LiveResources {
  @override
  void reload() => _load();
  late final CoreApi _api = widget.session.api;
  List<SkillSummary>? _skills;
  String? _access;
  bool _changingAccess = false;
  String? _error;
  final _toggling = <String>{};

  @override
  void initState() {
    super.initState();
    _skills = widget.session.queries.peek(Queries.skills);
    _access = widget.session.queries.peek(Queries.skillAccess);
    watchResources(widget.session, {'skills'}, () async {
      if (_toggling.isNotEmpty || _changingAccess || _loading) throw const RetryResource();
      await _load();
      if (_error != null) throw const RetryResource();
    });
    _load();
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  int _readVersion = 0;
  bool _loading = false;
  Future<void> _load() async {
    if (!mounted) return;
    if (_error != null) setState(() => _error = null);
    final version = ++_readVersion;
    final accessBefore = _access;
    _loading = true;
    try {
      await Future.wait([
        _guard(context, widget.session, _fail, () async {
          final rows = await widget.session.queries.fetch(Queries.skills);
          if (mounted && version == _readVersion) setState(() => _skills = rows);
        }),
        _guard(context, widget.session, _fail, () async {
          final access = await widget.session.queries.fetch(Queries.skillAccess);
          if (mounted && version == _readVersion && !_changingAccess && _access == accessBefore) {
            setState(() => _access = access);
          }
        }),
      ]);
    } finally {
      if (version == _readVersion) _loading = false;
    }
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
    if (_toggling.contains(s.id)) return;
    setState(() => _toggling.add(s.id));
    try {
      await _api.setSkillEnabled(s.id, enabled);
      await _load();
    } finally {
      if (mounted) setState(() => _toggling.remove(s.id));
    }
  });

  Future<void> _import() async {
    await _guard(context, widget.session, _fail, () async {
      final file = await openFile(
        acceptedTypeGroups: [
          XTypeGroup(label: context.l10n.skillsSkillZip, extensions: ['zip'], mimeTypes: ['application/zip']),
        ],
      );
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      final s = await _api.importSkill(bytes);
      await _load();
      if (mounted) {
        TRToast.show(
          context,
          message: context.l10n.skillsImported(s.summary.name.toString()),
          variant: TRStatusVariant.success,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final skills = _skills;
    return SettingsPage(
      pattern: Collection(
        create: (label: context.l10n.skillsNewSkill, invoke: () => context.go(Routes.skill('new'))),
        secondary: [
          TRPaneAction(
            iconOnly: true,
            icon: LucideIcons.upload,
            onPressed: widget.session.isDemo ? null : _import,
            label: context.l10n.skillsImport,
          ),
        ],
      ),
      leading: widget.leading,
      title: Text(context.l10n.settingsSkills),
      error: _error,
      retry: _load,
      children: [
        if (_access != null || _error == null)
          TRSettingsGroup(
            children: [
              if (_access == null)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.skillsLetUnumManageSkills),
                  description: Text(context.l10n.skillsCreateUpdateOrDeleteSkillsYourApproval),
                  trailing: const LoadingRegion(child: loadingSwitch),
                )
              else
                TRNavigationRow.toggle(
                  label: Text(context.l10n.skillsLetUnumManageSkills),
                  description: Text(context.l10n.skillsCreateUpdateOrDeleteSkillsYourApproval),
                  checked: _access == 'read_write',
                  onChanged: _changingAccess ? null : (v) => _setAccess(v ? 'read_write' : 'read'),
                ),
            ],
          ),
        ...settingsCollection(
          items: skills,
          error: _error,
          skeleton: const LoadingRows(
            settings: true,
            widths: [.56, .42, .64],
            leading: Icon(LucideIcons.bookOpenText),
            description: true,
            trailing: loadingSwitch,
          ),
          empty: SettingsEmptyState.action(
            context.l10n.skillsNewSkill,
            description: context.l10n.skillsNoSkillsYetCreateOneOrImport,
            onPressed: () => context.go(Routes.skill("new")),
          ),
          content: (skills) => [
            TRSettingsGroup(
              children: [
                for (final s in skills)
                  _skillRow(
                    context,
                    s,
                    onOpen: () => context.go(Routes.skill(s.id)),
                    onToggle: _toggling.contains(s.id) ? null : (v) => _toggle(s, v),
                  ),
              ],
            ),
            if (skills.any((s) => s.source != 'system'))
              TRText(context.l10n.skillsTurnedOffSkillsAreKeptButThe, color: TRTextColor.muted),
          ],
        ),
      ],
    );
  }
}

TRNavigationRow _skillRow(
  BuildContext context,
  SkillSummary s, {
  required VoidCallback onOpen,
  required ValueChanged<bool>? onToggle,
}) {
  final meta = [
    if (s.files.isNotEmpty) context.l10n.skillsFileCount(s.files.length),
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
        ? TRTooltip(message: context.l10n.skillsSystemReadOnly, child: const Icon(LucideIcons.lockKeyhole))
        : TRSwitch(
            checked: s.enabled,
            disabled: onToggle == null,
            onCheckedChange: onToggle,
            semanticLabel: context.l10n.commonUse(s.name.toString()),
          ),
  );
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

class _SkillEditorState extends State<SkillEditor> with SettingsEditorController, LiveResources {
  late final CoreApi _api = widget.session.api;
  final _name = TextEditingController();
  final _description = TextEditingController();
  AssetDocuments _draft = AssetDocuments({'': ''}, selected: '', fixed: {''});
  String? _revision;
  (String, String, bool) _initial = ('', '', true);
  bool _expanded = false;
  String? _created;
  @override
  bool get saving => _saving;
  @override
  bool get dirty => _draft.dirty || _initial != (_name.text, _description.text, _enabled);

  bool _system = false;
  bool _enabled = true;
  bool _loading = true, _loadFailed = false;
  bool _saving = false;
  String? _error;

  bool get _isNew => widget.id == 'new';

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.skill);
    if (!_isNew) watchResources(widget.session, {'skills'}, _sync);
    _load();
  }

  @override
  void dispose() {
    _draft.dispose();
    _name.dispose();
    _description.dispose();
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
      _apply(s);
    });
    if (mounted) {
      setState(() {
        _loading = false;
        _loadFailed = _error != null;
      });
    }
  }

  bool get _editing =>
      _loading || _saving || _expanded || dirty || ModalRoute.of(context)?.isCurrent == false;

  Future<void> _sync() async {
    if (_editing) throw const RetryResource();
    final revision = _revision;
    try {
      final s = await _api.skill(widget.id);
      if (!mounted) return;
      if (_editing || revision != _revision) throw const RetryResource();
      if (!_loadFailed && revision != null && revision == s.summary.revision) return;
      _apply(s);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (_editing || revision != _revision) throw const RetryResource();
      if (e.status != 404) rethrow;
      setState(() {
        _error = e.message;
        _loadFailed = true;
      });
    }
  }

  void _apply(SkillDetail s) {
    setState(() {
      _loadFailed = false;
      _error = null;
      _name.text = s.summary.name;
      _description.text = s.summary.description;
      final old = _draft;
      final selected = old.selected;
      // Let the current editor detach from its controllers before disposal.
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      _draft = AssetDocuments(
        {'': s.body, for (final f in s.files) f.path: f.content},
        selected: s.files.any((file) => file.path == selected) ? selected : '',
        fixed: {''},
      );
      _revision = s.summary.revision;
      _system = s.summary.source == 'system';
      _enabled = s.summary.enabled;
      _initial = (_name.text, _description.text, _enabled);
    });
  }

  Future<void> _save() async {
    if (_saving || _loading || _loadFailed || _system) return;
    final files = _draft.files;
    final info = (_name.text, _description.text, _enabled);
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
        body: files['']!,
        enabled: _enabled,
        files: [
          for (final f in files.entries)
            if (f.key.isNotEmpty) SkillFileData(path: f.key, content: f.value),
        ],
      );
      if (!mounted) return;
      _draft.markSaved(files);
      _initial = info;
      _revision = saved.summary.revision;
      TRToast.show(
        context,
        message: context.l10n.skillsSaved(saved.summary.name.toString()),
        variant: TRStatusVariant.success,
      );
      if (_isNew) _created = saved.summary.id;
    });
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (_error?.contains('skill changed') ?? false) _error = context.l10n.draftConflict;
    });
    if (!_expanded && _created != null) context.go(Routes.skill(_created!));
  }

  Future<void> _expand() async {
    setState(() => _expanded = true);
    await openAssetEditor(
      context,
      _draft,
      _name.text.isEmpty ? context.l10n.skillsNewSkill : _name.text,
      () async {
        await _save();
        if (_error != null) throw _error!;
      },
    );
    if (!mounted) return;
    setState(() => _expanded = false);
    if (_created != null) context.go(Routes.skill(_created!));
  }

  Future<void> _delete() async {
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.commonDeletePrompt(_name.text.toString()),
      action: context.l10n.commonDelete,
      description: context.l10n.skillsTheSkillAndItsFilesAreDeleted,
    );
    if (ok != true || !mounted) return;
    if (_saving) return;
    setState(() => _saving = true);
    await _guard(context, widget.session, _fail, () async {
      await _api.deleteSkill(widget.id);
      releaseDraft();
      if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
    });
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    if (_system) {
      return SettingsPage(
        pattern: const Detail(),
        leading: widget.leading,
        title: Text(_name.text),
        children: [
          Section(
            title: context.l10n.skillsSystemSkillReadOnly,
            description: _description.text,
            child: SelectionArea(child: ChatMarkdown(_draft.files['']!)),
          ),
        ],
      );
    }
    return SettingsPage(
      pattern: Editing(
        label: context.l10n.commonSave,
        busy: _saving,
        save: _loading || _loadFailed ? null : _save,
        remove: !_isNew && !_loading && !_loadFailed
            ? TRPaneAction(
                iconOnly: true,
                label: context.l10n.requestDeleteSkill,
                icon: LucideIcons.trash2,
                onPressed: _saving ? null : _delete,
              )
            : null,
      ),
      leading: widget.leading,
      title: Text(
        _isNew ? context.l10n.skillsNewSkill : (_name.text.isEmpty ? context.l10n.skillsSkill : _name.text),
      ),
      error: _error,
      retry: _loadFailed ? _load : null,
      children: [
        if (_loading) ...[
          Section(
            title: context.l10n.skillsAbout,
            child: LoadingRegion(
              child: TRSettingsForm(
                children: [
                  for (final (label, help) in [
                    (context.l10n.commonName, context.l10n.skillsLowercaseLettersDigitsAndDashes),
                    (context.l10n.skillsWhenToUseIt, context.l10n.skillsSelectionHint),
                  ])
                    Stack(
                      children: [
                        Visibility(
                          visible: false,
                          maintainSize: true,
                          maintainState: true,
                          maintainAnimation: true,
                          child: TRTextField(label: label, helperText: help),
                        ),
                        Positioned.fill(child: LoadingField(label: label)),
                      ],
                    ),
                  TRNavigationRow.staticContent(
                    label: Text(context.l10n.skillsUseThisSkill),
                    trailing: loadingSwitch,
                  ),
                ],
              ),
            ),
          ),
          Section(
            title: context.l10n.draftContent,
            child: const SizedBox(
              height: TRMeasurements.inlinePanelWidth,
              child: LoadingRegion(
                child: TRDocumentLayout(
                  toolbar: TRDocumentToolbar(title: LoadingLine(.3)),
                  child: TRSkeleton(shape: TRSkeletonShape.rectangle),
                ),
              ),
            ),
          ),
        ] else if (!_loadFailed) ...[
          Section(
            title: context.l10n.skillsAbout,
            child: TRSettingsForm(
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
                TRNavigationRow.toggle(
                  label: Text(context.l10n.skillsUseThisSkill),
                  checked: _enabled,
                  onChanged: _saving ? null : (v) => setState(() => _enabled = v),
                ),
              ],
            ),
          ),
          Section(
            title: context.l10n.draftContent,
            child: SizedBox(
              height: TRMeasurements.inlinePanelWidth,
              child: _expanded ? null : AssetContent(_draft, key: ObjectKey(_draft), expand: _expand),
            ),
          ),
        ],
      ],
    );
  }
}
