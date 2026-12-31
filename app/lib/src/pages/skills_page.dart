import '../resource_actions.dart';
import '../action_roles.dart';
import '../command_lane.dart';

import 'package:unum_app/src/l10n/localization.dart';

import '../editor.dart';
import '../live_resources.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:file_selector/file_selector.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

import 'asset_documents.dart';
import '../files/actions.dart';
import '../files/source.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../loading.dart';
import '../text_roles.dart';
import '../widgets.dart';

bool _validSkillName(String name) =>
    RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$').hasMatch(name) && !name.endsWith('-');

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

class _SkillsSettingsState extends State<SkillsSettings>
    with CommandLane, ResourceActions, ReloadOnReturn, LiveResources {
  @override
  void reload() => _load();
  late final CoreApi _api = widget.session.api;
  List<SkillSummary>? _skills;

  @override
  AppSession get session => widget.session;
  static final _importKey = Object();
  @override
  void initState() {
    super.initState();
    _skills = widget.session.queries.peek(Queries.skills);

    watchResources(widget.session, {'skills'}, () async {
      if (commandBusy || refreshing) throw const RetryResource();
      await _load();
      if (readFailed) throw const RetryResource();
    });
    _load();
  }

  Future<void> _load() => refreshParts((version) async {
    await readPart(version, () => session.queries.fetch(Queries.skills), (value) => _skills = value);
  });

  Future<void> _toggle(SkillSummary s, bool enabled) => writeResource(s.id, () async {
    await _api.setSkillEnabled(s.id, enabled);
    await _reloadSkills();
  });

  Future<void> _reloadSkills() async {
    if (!mounted) return;
    session.queries.invalidate([Queries.skills]);
    await _load();
  }

  Future<void> _import() async {
    await writeResource(_importKey, () async {
      final file = await openFile(
        acceptedTypeGroups: [
          XTypeGroup(label: context.l10n.skillsSkillZip, extensions: ['zip'], mimeTypes: ['application/zip']),
        ],
      );
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      final s = await _api.importSkill(bytes);
      await _reloadSkills();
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
    final create = CollectionCreate(context.l10n.skillsNewSkill, () => Routes.openChild(context, 'new'));
    return SettingsPage(
      pattern: Collection(
        create: create,
        secondary: [
          TRPaneAction(
            label: context.l10n.skillsImport,
            icon: LucideIcons.upload,
            iconOnly: true,
            onPressed: widget.session.isDemo || commandActive(_importKey) ? null : _import,
          ),
        ],
      ),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.skills),
      error: error,
      retry: () => reconcile(_load),
      children: [
        ...settingsCollection(
          items: skills,
          error: error,
          skeleton: const LoadingRows(
            settings: true,
            disclosure: false,
            widths: [.56, .42, .64],
            description: true,
            trailing: loadingSwitch,
          ),
          empty: create.empty(description: context.l10n.skillsNoSkillsYetCreateOneOrImport),
          content: (skills) => [
            TRSettingsGroup(
              children: [
                for (final s in skills)
                  _skillRow(
                    context,
                    s,
                    onOpen: () => Routes.openChild(context, Uri.encodeComponent(s.id)),
                    onToggle: commandActive(s.id) ? null : (v) => _toggle(s, v),
                  ),
              ],
            ),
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
  final system = s.source == 'system';
  final toggle = TRSwitch(
    checked: s.enabled,
    disabled: system || onToggle == null,
    onCheckedChange: system ? null : onToggle,
    semanticLabel: system
        ? '${s.name} ? ${context.l10n.skillsSystemReadOnly}'
        : context.l10n.commonUse(s.name.toString()),
  );
  return TRNavigationRow(
    label: Text(s.name),
    description: Text(s.description),
    disclosure: false,
    onPressed: onOpen,
    trailing: system ? TRTooltip(message: context.l10n.skillsSystemReadOnly, child: toggle) : toggle,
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

class _SkillEditorState extends State<SkillEditor> with CommandLane, SettingsEditorController, LiveResources {
  late final CoreApi _api = widget.session.api;
  final _name = TextEditingController();
  final _description = TextEditingController();
  bool _nameEdited = false, _whenEdited = false;
  bool get _validName => _validSkillName(_name.text.trim());
  bool get _validWhen {
    final when = _description.text.trim();
    return when.isNotEmpty && when.runes.length <= 1024;
  }

  AssetDocuments _draft = AssetDocuments({'': ''}, selected: '', fixed: {''});
  String? _revision;
  (String, String, bool) _initial = ('', '', true);
  final _body = TextEditingController();
  bool _filesOpen = false;
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _bodyChanged || _draft.dirty || _initial != _info;

  // The server trims these fields, so outer whitespace is not a change.
  (String, String, bool) get _info => (_name.text.trim(), _description.text.trim(), _enabled);

  bool get _bodyChanged => _body.text != _draft.body;
  // Save is unavailable while a required field is invalid, so explain why once
  // that field was edited or the author moved on to the instructions.
  bool get _nameError => !_validName && (_nameEdited || _bodyChanged);
  bool get _whenError => !_validWhen && (_whenEdited || _bodyChanged);
  bool get _canSave => dirty && _validName && _validWhen;
  (bool, bool, bool)? _shown;
  (bool, bool, bool) get _formState => (_canSave, _nameError, _whenError);
  void _draftChanged() {
    if (mounted && _formState != _shown) setState(() {});
  }

  bool _system = false;
  bool _enabled = true;
  bool _loading = true, _loadFailed = false;
  String? _error;

  Query<SkillDetail> get _detail {
    final id = widget.id;
    return widget.session.queries.key(('skills', id), (api) => api.skill(id));
  }

  bool get _isNew => widget.id == 'new';

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.skill);
    if (!_isNew) {
      watchResources(widget.session, {'skills'}, _sync);
      final cached = widget.session.queries.peek(_detail);
      if (cached != null) {
        _apply(cached);
        _loading = false;
      }
    }
    for (final field in [_name, _description, _body]) {
      field.addListener(_draftChanged);
    }
    _load();
  }

  @override
  void dispose() {
    _draft.dispose();
    _body.dispose();
    _name.dispose();
    _description.dispose();
    super.dispose();
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  Future<void> _load() async {
    if (_revalidating) return;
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
    _revalidating = true;
    final revision = _revision;
    await _guard(
      context,
      widget.session,
      (message) {
        if (mounted && !commandBusy && revision == _revision && !dirty) _fail(message);
      },
      () async {
        final s = await widget.session.queries.fetch(_detail);
        if (!mounted) return;
        // A warm editor is interactive while the request is pending.
        if (!_loading && (_editing || revision != _revision)) return;
        _accept(s);
      },
    );
    _revalidating = false;
    if (mounted && _loading) {
      setState(() {
        _loading = false;
        _loadFailed = _error != null;
      });
    }
  }

  bool _revalidating = false;
  bool get _editing => _loading || commandBusy || dirty || ModalRoute.of(context)?.isCurrent == false;

  Future<void> _sync() async {
    if (_revalidating || _editing) throw const RetryResource();
    final revision = _revision;
    try {
      final s = await widget.session.queries.fresh(_detail);
      if (!mounted) return;
      if (_editing || revision != _revision) throw const RetryResource();
      _accept(s);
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

  void _accept(SkillDetail s) {
    if (!_loadFailed && _revision != null && _revision == s.summary.revision) {
      if (_error != null) setState(() => _error = null);
      return;
    }
    _apply(s);
  }

  void _apply(SkillDetail s) {
    setState(() {
      _loadFailed = false;
      _error = null;
      _nameEdited = _whenEdited = false;
      _name.text = s.summary.name;
      _description.text = s.summary.description;
      _body.text = s.body;
      final old = _draft;
      final selected = old.selected;
      // Let the current editor detach from its controllers before disposal.
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      _draft = AssetDocuments(
        {'': s.body, for (final f in s.files) f.path: f.content},
        selected: s.files.any((file) => file.path == selected) ? selected : '',
        fixed: {''},
        directories: s.directories,
      );
      _revision = s.summary.revision;
      _system = s.summary.source == 'system';
      _enabled = s.summary.enabled;
      _initial = _info;
    });
  }

  Future<void> _save() async {
    if (_loading || _loadFailed || _system || !_canSave) return;
    String? created;
    await runCommand(
      () => _guard(context, widget.session, _fail, () async {
        final files = _draft.files..[''] = _body.text;
        final directories = _draft.directories;
        final info = _info;
        final saved = await _api.saveSkill(
          revision: _revision,
          directories: directories,
          // Omit metadata so the server preserves imported front matter.
          id: _isNew ? null : widget.id,
          name: info.$1,
          description: info.$2,
          body: files['']!,
          enabled: _enabled,
          files: [
            for (final f in files.entries)
              if (f.key.isNotEmpty) SkillFileData(path: f.key, content: f.value),
          ],
        );
        if (!mounted) return;
        _draft.replaceBody(files['']!);
        _draft.markSaved(files, directories: directories);
        _initial = info;
        _revision = saved.summary.revision;
        TRToast.show(
          context,
          message: context.l10n.skillsSaved(saved.summary.name.toString()),
          variant: TRStatusVariant.success,
        );
        if (_isNew) created = saved.summary.id;
      }),
      onStart: () => _error = null,
      onFinish: () {
        if (_error?.contains('skill changed') ?? false) _error = context.l10n.draftConflict;
      },
    );
    if (mounted && created != null) Routes.replaceLeaf(context, Uri.encodeComponent(created!));
  }

  bool _removing = false;
  Future<void> _delete() async {
    final id = widget.id;
    final savedName = _initial.$1;
    final l = context.l10n;
    await runCommand(
      () async {
        await _guard(context, widget.session, _fail, () async {
          if (widget.id != id || _initial.$1 != savedName) return;
          await _api.deleteSkill(id);
          if (!mounted) return;
          releaseDraft();
          if (ModalRoute.of(context)!.isCurrent) context.pop();
        });
      },
      onStart: () => _removing = true,
      onFinish: () => _removing = false,
      confirm: () => confirmSettingsDanger(
        context,
        title: l.commonDeletePrompt(savedName),
        action: l.commonDelete,
        description: [l.skillsTheSkillAndItsFilesAreDeleted, if (dirty) l.discardChanges].join('\n\n'),
      ),
    );
  }

  void _downloadZip() {
    final id = widget.id;
    exportFile(
      context,
      FileSource('${_initial.$1}.zip', () => _api.exportSkill(id), mime: 'application/zip'),
    );
  }

  Future<void> _file([String? path]) async {
    final draft = _draft;
    final l = context.l10n;
    if (path == null && draft.docs.length > 64) {
      _fail(l.skillsLimit);
      return;
    }
    final initialName = path ?? '';
    final initialText = draft.files[path] ?? '';
    var name = initialName;
    var text = initialText;
    String? error;
    final result = await showTRDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) {
          void done() {
            final raw = name.trim();
            final target = raw.split('/').last.contains('.') ? raw : '$raw.md';
            if (raw.isEmpty || raw.endsWith('/') || !draft.valid(target, rename: path != null, from: path)) {
              update(() => error = l.draftPathError);
            } else if (!supportedSkillFile(target)) {
              update(() => error = l.skillsTextOnly);
            } else {
              Navigator.pop(c, target);
            }
          }

          return AppEditor(
            changed: name != initialName || text != initialText,
            title: Text(path == null ? l.skillsAddReference : l.skillsReferences),
            content: TRSettingsForm(
              children: [
                TRTextField(
                  label: l.skillsPath,
                  placeholder: 'references/guide.md',
                  initialValue: initialName,
                  autofocus: path == null,
                  errorText: error,
                  onChanged: (v) => update(() {
                    name = v;
                    error = null;
                  }),
                ),
                TRTextField(
                  label: l.draftContent,
                  initialValue: initialText,
                  minLines: 6,
                  maxLines: null,
                  onChanged: (v) => update(() => text = v),
                ),
                if (path != null)
                  TRNavigationRow(
                    disclosure: false,
                    onPressed: () async {
                      final yes = await confirmSettingsDanger(
                        c,
                        title: l.commonDeletePrompt(path),
                        action: l.skillsRemoveFile,
                        description: l.skillsLinksHint,
                      );
                      if (yes == true && c.mounted) Navigator.pop(c, '');
                    },
                    label: AppText.destructive(l.skillsRemoveFile),
                  ),
              ],
            ),
            primaryAction: TRButton(intent: AppAction.commit, onPressed: done, child: Text(l.chatDone)),
          );
        },
      ),
    );
    if (!mounted || result == null || draft != _draft) return;
    setState(() {
      if (result.isEmpty) {
        draft.remove(path);
      } else {
        if (path != null && path != result) draft.put(result, rename: true, from: path);
        if (path == null) {
          draft.put(result, rename: false, content: text);
        } else {
          draft.replaceText(result, text);
        }
        _filesOpen = true;
      }
    });
  }

  Iterable<TRSettingsRow> _references() sync* {
    final l = context.l10n;
    final paths = _draft.docs.keys.where((p) => p.isNotEmpty).toList()..sort();
    if (paths.isNotEmpty) {
      yield TRDisclosureRow(
        open: _filesOpen,
        onOpenChange: (open) => setState(() => _filesOpen = open),
        label: Text(l.skillsReferences),
        summary: Text(l.skillsFileCount(paths.length)),
        content: TRDividedRows(
          children: [
            for (final path in paths)
              TRNavigationRow(
                disclosure: false,
                label: Text(path),
                onPressed: _system || commandBusy ? null : () => _file(path),
              ),
          ],
        ),
      );
    }
    yield TRNavigationRow(
      key: const ValueKey('reference-add'),
      disclosure: false,
      trailing: const Icon(LucideIcons.plus),
      onPressed: _system || _loading || commandBusy ? null : () => _file(),
      label: Text(l.skillsAddReference),
    );
  }

  @override
  Widget build(BuildContext context) {
    _shown = _formState;
    final ready = !_loading && !_loadFailed && !commandBusy;
    // Creating a skill replaces this page, so edits made meanwhile would be lost.
    final editable = !_system && !commandBusy;
    final l = context.l10n;
    final form = TRFlowColumn.pageGroups(
      children: [
        TRFlowColumn.related(
          children: [
            TRSettingsForm(
              children: [
                TRNavigationRow.toggle(
                  label: Text(l.skillsUseThisSkill),
                  checked: _enabled,
                  onChanged: !ready || _system ? null : (v) => setState(() => _enabled = v),
                ),
                TRTextField(
                  enabled: editable,
                  inlineValue: true,
                  label: l.commonName,
                  controller: _name,
                  placeholder: 'pdf-report',
                  textInputAction: TextInputAction.next,
                  onChanged: (_) => setState(() => _nameEdited = true),
                  errorText: _nameError ? l.skillsLowercaseLettersDigitsAndDashes : null,
                ),
                TRTextField(
                  enabled: editable,
                  label: l.skillsWhenToUseIt,
                  controller: _description,
                  onChanged: (_) => setState(() => _whenEdited = true),
                  errorText: _whenError ? l.skillsWhenRequired : null,
                  maxLines: null,
                  placeholder: l.skillsUseWhenTheUserAsksForA,
                ),
              ],
            ),
            if (_isNew && !_nameError) AppText.support(l.skillsLowercaseLettersDigitsAndDashes),
          ],
        ),
        TRSettingsForm(
          children: [
            TRTextField(
              enabled: editable,
              label: l.skillsInstructions,
              controller: _body,
              minLines: 10,
              maxLines: null,
              placeholder: l.skillsSteps,
            ),
          ],
        ),
        TRSettingsGroup(children: _references().toList()),
        if (!_isNew)
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                disclosure: false,
                leading: const Icon(LucideIcons.download),
                label: Text(l.skillsExportZip),
                onPressed: ready ? _downloadZip : null,
              ),
              settingsDangerRow(
                busy: !ready,
                dirty: dirty,
                label: l.requestDeleteSkill,
                onPressed: ready && !_system ? _delete : null,
              ),
            ],
          ),
      ],
    );
    return SettingsPage(
      pattern: Editing(
        dirty: dirty,
        valid: ready && !_system && _validName && _validWhen,
        label: l.commonSave,
        busy: commandRunning(),
        showSaveProgress: !_removing,
        save: ready && !_system && _canSave ? _save : null,
      ),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        _isNew
            ? l.skillsNewSkill
            : _system
            ? l.skillsSystemSkillReadOnly
            : l.skillsEditTitle,
      ),
      error: _error,
      retry: _loadFailed || (!_isNew && !dirty && !commandBusy) ? _load : null,
      children: [if (!_loadFailed) _loading ? LoadingRegion(child: form) : form],
    );
  }
}
