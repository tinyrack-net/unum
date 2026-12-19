import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';

/// New project: pick an environment and a folder in it (browsed through the
/// server), then a name. Returns the created project.
class NewProjectDialog extends StatefulWidget {
  const NewProjectDialog({required this.session, super.key});

  final AppSession session;

  @override
  State<NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<NewProjectDialog> {
  late final CoreApi _api = widget.session.api;
  final _name = TextEditingController();
  final _path = TextEditingController();
  List<EnvInfo>? _envs;
  String? _env;
  List<String>? _dirs;
  String? _error;
  bool _busy = false;
  bool _nameTouched = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    _path.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    try {
      final envs = (await widget.session.fetchEnvironments())
          .where((e) => e.enabled && e.state == 'connected')
          .toList();
      if (!mounted) return;
      setState(() => _envs = envs);
      if (envs.isNotEmpty) _pickEnv(envs.first);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  bool _drivePicker = false;

  void _pickEnv(EnvInfo env) {
    _drivePicker = env.os == 'windows';
    final start = _drivePicker
        ? ''
        : env.provider == 'sandbox'
        ? '/workspace'
        : '/';
    setState(() => _env = env.name);
    _browse(start);
  }

  bool get _windows => _path.text.contains('\\') && !_path.text.contains('/');

  String _join(String base, String name) {
    if (_drivePicker && base.isEmpty) return name;
    final sep = _windows ? '\\' : '/';
    return base.endsWith(sep) ? '$base$name' : '$base$sep$name';
  }

  String? _parent(String path) {
    final sep = _windows ? '\\' : '/';
    final trimmed = path.endsWith(sep) && path.length > 1 ? path.substring(0, path.length - 1) : path;
    final i = trimmed.lastIndexOf(sep);
    if (i < 0) return _drivePicker && trimmed.endsWith(':') ? '' : null;
    if (i == 0) return trimmed == sep ? null : sep;
    final parent = trimmed.substring(0, i);
    // C: -> C:\
    return parent.endsWith(':') ? '$parent$sep' : parent;
  }

  int _request = 0;
  Future<void> _browse(String path) async {
    final request = ++_request;
    final env = _env;
    if (env == null) return;
    setState(() {
      _path.text = path;
      _dirs = null;
      _error = null;
      if (!_nameTouched) _name.text = _baseName(path);
    });
    try {
      final dirs = await _api.envDirs(env, path);
      if (mounted && request == _request) {
        setState(() => _dirs = dirs);
      }
    } on ApiException catch (e) {
      if (mounted && request == _request) setState(() => _error = e.message);
    }
  }

  String _baseName(String path) {
    final parts = path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty && !p.endsWith(':')).toList();
    return parts.isEmpty ? '' : parts.last;
  }

  Future<void> _create() async {
    final env = _env;
    if (env == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final p = await widget.session.createProject(
        name: _name.text.trim(),
        env: env,
        path: _path.text.trim(),
      );
      if (mounted) Navigator.pop(context, p);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final envs = _envs;
    final dirs = _dirs;
    final parent = _parent(_path.text);
    return TRDialog(
      title: Text(context.l10n.homeNewProject),
      description: Text(context.l10n.projectAProjectIsAFolderInAn),
      content: SizedBox(
        width: 520,
        child: envs == null && _error != null
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TRText(_error!, color: TRTextColor.danger),
                  TRButton(onPressed: _load, child: Text(context.l10n.routerRetry)),
                ],
              )
            : envs != null && envs.isEmpty
            ? const TRText(
                'No environment is connected. Connect one in Settings → Environments.',
                color: TRTextColor.muted,
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.medium,
                children: [
                  if (envs == null)
                    LoadingRegion(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: TRSpacing.medium,
                        children: [
                          LoadingField(label: context.l10n.projectEnvironment),
                          LoadingField(label: context.l10n.projectFolder),
                          TRText(
                            context.l10n.projectTypeAPathAndPressEnterOr,
                            variant: TRTextVariant.bodySm,
                            color: TRTextColor.muted,
                          ),
                        ],
                      ),
                    )
                  else ...[
                    TRSelect<String>.controlled(
                      label: context.l10n.projectEnvironment,
                      width: double.infinity,
                      value: _env,
                      items: [
                        for (final e in envs)
                          TRSelectItem(
                            value: e.name,
                            label: e.displayName == e.name ? e.name : '${e.displayName} (${e.name})',
                          ),
                      ],
                      onValueChange: (v) => _pickEnv(envs.firstWhere((e) => e.name == v)),
                    ),
                    TRTextField(
                      label: context.l10n.projectFolder,
                      controller: _path,
                      onEditingComplete: _path.clearComposing,
                      onSubmitted: (v) => _browse(v.trim()),
                      helperText: context.l10n.projectTypeAPathAndPressEnterOr,
                    ),
                  ],
                  Container(
                    constraints: const BoxConstraints(maxHeight: 220),
                    decoration: BoxDecoration(
                      border: Border.all(color: context.tinyrackTheme.border),
                      borderRadius: const BorderRadius.all(TRRadii.large),
                    ),
                    child: dirs == null && _error == null
                        ? const LoadingRegion(
                            child: SingleChildScrollView(
                              padding: EdgeInsets.all(TRSpacing.extraSmall),
                              child: LoadingRows(
                                leading: Icon(LucideIcons.folder),
                                widths: [.5, .34, .56, .41],
                              ),
                            ),
                          )
                        : ListView(
                            shrinkWrap: true,
                            padding: const EdgeInsets.all(TRSpacing.extraSmall),
                            children: [
                              if (parent != null)
                                TRNavigationRow(
                                  leading: const Icon(LucideIcons.cornerLeftUp),
                                  label: const Text('..'),
                                  disclosure: false,
                                  onPressed: () => _browse(parent),
                                ),
                              for (final d in dirs ?? const <String>[])
                                TRNavigationRow(
                                  leading: const Icon(LucideIcons.folder),
                                  label: Text(d, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  disclosure: false,
                                  onPressed: () => _browse(_join(_path.text, d)),
                                ),
                              if (dirs != null && dirs.isEmpty)
                                Padding(
                                  padding: EdgeInsets.all(TRSpacing.medium),
                                  child: TRText(
                                    context.l10n.projectNoFoldersHere,
                                    variant: TRTextVariant.bodySm,
                                    color: TRTextColor.muted,
                                  ),
                                ),
                            ],
                          ),
                  ),
                  if (envs == null)
                    LoadingRegion(child: LoadingField(label: context.l10n.commonName))
                  else
                    TRTextField(
                      label: context.l10n.commonName,
                      controller: _name,
                      onChanged: (_) => _nameTouched = true,
                    ),
                  if (_error != null) ...[
                    TRText(_error!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
                    if (dirs == null)
                      TRButton(
                        onPressed: () => _browse(_path.text.trim()),
                        child: Text(context.l10n.routerRetry),
                      ),
                  ],
                ],
              ),
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy || _env == null || _name.text.trim().isEmpty || _path.text.trim().isEmpty
                ? null
                : _create,
            child: Text(context.l10n.projectCreateProject),
          ),
        ],
      ),
    );
  }
}
