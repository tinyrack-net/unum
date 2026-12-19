import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import '../core_client.dart';
import '../loading.dart';
import '../session.dart';

class NewProjectDialog extends StatefulWidget {
  const NewProjectDialog({required this.session, super.key});
  final AppSession session;

  @override
  State<NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<NewProjectDialog> {
  final _search = TextEditingController();
  final _name = TextEditingController();
  final _history = <String>[];
  final _locations = <String, String>{};
  SharedPreferences? _prefs;
  List<EnvInfo>? _envs;
  EnvInfo? _env;
  List<String>? _dirs;
  String _path = '';
  String? _error;
  bool _new = false;
  bool _hidden = false;
  bool _busy = false;
  int _request = 0;

  String get _key => 'picker.${widget.session.api.config.baseUrl}';
  String get _recentKey => '$_key.recent.${_env!.name}';
  bool get _windows => _env?.os == 'windows';
  String get _sep => _windows ? '\\' : '/';
  String get _home => _env?.provider == 'sandbox' ? '/workspace' : _env?.home ?? (_windows ? '' : '/');
  String get _query => _search.text.trim();
  String get _folder => _name.text.trim();
  bool get _absolute =>
      _query.startsWith('/') ||
      _query == '~' ||
      _query.startsWith('~/') ||
      RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(_query);
  String _join(String path, String child) =>
      path.isEmpty || path.endsWith(_sep) ? '$path$child' : '$path$_sep$child';
  String _base(String path) => path.split(_sep).where((s) => s.isNotEmpty).lastOrNull ?? path;
  String? _parent(String path) {
    if (path.isEmpty || path == '/') return null;
    if (_windows && path.length == 3) return '';
    final i = path.lastIndexOf(_sep);
    if (i < 0) return null;
    return path.substring(0, i == 0 || (_windows && i == 2) ? i + 1 : i);
  }

  String _canonical(String path) {
    if (_windows) path = path.replaceAll('/', '\\');
    final parts = path.split(_sep).where((s) => s.isNotEmpty && s != '.').toList();
    if (_windows) return parts.length == 1 ? '${parts.first}\\' : parts.join(_sep);
    return '/${parts.join('/')}';
  }

  Project? _registered(String path) =>
      widget.session.projects?.where((p) => p.env == _env?.name && _canonical(p.path) == path).firstOrNull;
  List<String> get _recent => _prefs?.getStringList(_recentKey) ?? [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _envs = null;
      _error = null;
    });
    try {
      final envs = (await widget.session.fetchEnvironments()).where((e) => e.enabled).toList();
      if (!mounted) return;
      _prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final last = _prefs!.getString(_key);
      final selected =
          envs.where((e) => e.name == last).firstOrNull ??
          envs.where((e) => e.state == 'connected').firstOrNull ??
          envs.firstOrNull;
      setState(() => _envs = envs);
      if (selected != null) _pick(selected);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _pick(EnvInfo env) {
    if (_env != null) _locations[_env!.name] = _path;
    _env = env;
    _history.clear();
    _browse(_locations[env.name] ?? _home, remember: false);
  }

  Future<void> _browse(String path, {bool remember = true}) async {
    final env = _env!;
    final request = ++_request;
    FocusScope.of(context).unfocus();
    setState(() {
      if (remember && path != _path) _history.add(_path);
      _search.clear();
      _path = path;
      _dirs = null;
      _error = null;
    });
    if (env.state != 'connected') return;
    try {
      final dirs = await widget.session.api.envDirs(env.name, path);
      if (mounted && request == _request) setState(() => _dirs = dirs);
    } on ApiException catch (e) {
      if (mounted && request == _request) setState(() => _error = e.message);
    }
  }

  void _submitSearch(String value) {
    if (_absolute) {
      final path = _query == '~'
          ? _home
          : _query.startsWith('~/')
          ? _join(_home, _query.substring(2))
          : _query;
      _browse(_canonical(path));
    } else if (_matches.isNotEmpty) {
      _browse(_join(_path, _matches.first));
    }
  }

  List<String> get _matches => [
    for (final d in _dirs ?? <String>[])
      if ((_hidden || !d.startsWith('.') || _query.startsWith('.')) &&
          d.toLowerCase().contains(_query.toLowerCase()))
        d,
  ];

  String? get _problem {
    if (!_new || _env == null) return null;
    if (!_env!.createDir) return context.l10n.projectUpdate;
    if (_folder == '.' ||
        _folder == '..' ||
        _folder.contains(RegExp(r'[/\\\x00]')) ||
        _folder.runes.length > 80) {
      return context.l10n.projectInvalid;
    }
    if (_dirs?.contains(_folder) == true) return context.l10n.projectExists;
    return null;
  }

  Future<void> _open() async {
    final env = _env!.name;
    final name = _new ? _folder : String.fromCharCodes(_base(_path).runes.take(80));
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final existing = _new ? null : _registered(_path);
      final project =
          existing ??
          await widget.session.createProject(name: name, env: env, path: _path, createFolder: _new);
      if (!mounted) return;
      final recent = {project.path, ..._recent}.take(5).toList();
      _prefs!.setString(_key, env);
      _prefs!.setStringList(_recentKey, recent);
      Navigator.pop(context, project);
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _busy = false;
        });
      }
    }
  }

  Widget _icon(IconData icon, String label, VoidCallback? action) =>
      TRIconButton(icon: Icon(icon), label: label, appearance: TRAppearance.ghost, onPressed: action);

  Widget _environment(bool phone) {
    final l = context.l10n;
    return TRSelect<String>.controlled(
      width: double.infinity,
      leading: const Icon(LucideIcons.monitor),
      placeholder: l.projectEnvironment,
      value: _env?.name,
      presentation: phone
          ? const TRSelectPresentation.sheet(maxExtent: 0.85)
          : const TRSelectPresentation.layer(),
      items: [
        for (final e in _envs ?? <EnvInfo>[])
          TRSelectItem(
            value: e.name,
            label: e.displayName == e.name ? e.name : '${e.displayName} (${e.name})',
            description: e.state == 'connected' ? e.os : l.projectOffline,
            enabled: e.state == 'connected',
          ),
      ],
      onValueChange: (v) => _pick(_envs!.firstWhere((e) => e.name == v)),
    );
  }

  Widget _toolbar() {
    final l = context.l10n;
    final parents = <String>[];
    for (String? p = _path; p != null; p = _parent(p)) {
      parents.add(p);
      if (p == _home) break;
    }
    return IgnorePointer(
      ignoring: _env == null || _env!.state != 'connected',
      child: Row(
        children: [
          _icon(
            LucideIcons.arrowLeft,
            l.projectBack,
            _history.isEmpty ? null : () => _browse(_history.removeLast(), remember: false),
          ),
          _icon(
            LucideIcons.arrowUp,
            l.projectUp,
            _parent(_path) == null ? null : () => _browse(_parent(_path)!),
          ),
          _icon(LucideIcons.house, l.projectHome, _env == null ? null : () => _browse(_home)),
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true,
                child: Row(
                  children: [
                    for (final p in parents.reversed) ...[
                      if (p != parents.last) const Icon(LucideIcons.chevronRight, size: 16),
                      TRButton(
                        appearance: TRAppearance.ghost,
                        onPressed: () => _browse(p),
                        child: Text(
                          p.isEmpty
                              ? l.projectDrives
                              : p == _home && _env?.provider != 'sandbox' && _env?.home != null
                              ? l.projectHome
                              : _base(p),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          _icon(
            _hidden ? LucideIcons.eyeOff : LucideIcons.eye,
            l.projectHidden,
            () => setState(() => _hidden = !_hidden),
          ),
        ],
      ),
    );
  }

  Widget _list() {
    final l = context.l10n;
    if (_envs?.isEmpty == true ||
        (_env != null && _env!.state != 'connected') ||
        (_dirs == null && _error != null)) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            spacing: TRSpacing.medium,
            children: [
              TRText(
                _error ?? (_env == null ? l.projectNoEnvironmentIsConnectedAddASandbox : l.projectOffline),
              ),
              TRButton(
                onPressed: _env == null || _env!.state != 'connected' ? _load : () => _browse(_path),
                child: Text(l.routerRetry),
              ),
            ],
          ),
        ),
      );
    }
    if (_dirs == null) {
      return const LoadingRegion(
        child: SingleChildScrollView(
          child: LoadingRows(leading: Icon(LucideIcons.folder), widths: [.45, .64, .3, .5]),
        ),
      );
    }
    final recent = _path == _home && _query.isEmpty ? _recent.where((p) => p != _path).toList() : <String>[];
    final matches = _matches;
    if (matches.isEmpty && recent.isEmpty) {
      return Center(
        child: TRText(_query.isEmpty ? l.projectNoFoldersHere : l.projectNoMatch, color: TRTextColor.muted),
      );
    }
    final prefix = recent.isEmpty ? 0 : recent.length + 2;
    return ListView.separated(
      separatorBuilder: (_, _) => const SizedBox(height: TRSpacing.extraSmall),
      key: ValueKey((_env!.name, _path, _query)),
      padding: EdgeInsets.zero,
      itemCount: prefix + matches.length,
      itemBuilder: (context, i) {
        if (i == 0 && prefix > 0) {
          return TRText(l.projectRecent, variant: TRTextVariant.label, color: TRTextColor.muted);
        }
        if (i == prefix - 1) {
          return TRText(l.projectFolder, variant: TRTextVariant.label, color: TRTextColor.muted);
        }
        final last = i < prefix;
        final path = last ? recent[i - 1] : _join(_path, matches[i - prefix]);
        return TRNavigationRow(
          leading: Icon(last ? LucideIcons.history : LucideIcons.folder),
          label: Text(_base(path), maxLines: 1, overflow: TextOverflow.ellipsis),
          description: last ? Text(path, maxLines: 1, overflow: TextOverflow.ellipsis) : null,
          onPressed: () => _browse(path),
        );
      },
    );
  }

  Widget _body(bool phone) {
    final l = context.l10n;
    final issue = _problem ?? (_dirs == null ? null : _error);
    final ready =
        _dirs != null &&
        _path.isNotEmpty &&
        _query.isEmpty &&
        (!_new || (_folder.isNotEmpty && _problem == null));
    final label = _new
        ? l.projectMake
        : _env != null && _registered(_path) != null
        ? l.projectGo
        : l.projectOpen;
    final action = TRButton(
      intent: TRIntent.primary,
      loading: _busy,
      onPressed: ready && !_busy ? _open : null,
      child: Text(label),
    );
    final target = _new ? _join(_path, _folder) : _path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.medium,
      children: [
        Row(
          spacing: TRSpacing.small,
          children: [
            Expanded(
              child: TRText(
                l.homeNewProject,
                color: TRTextColor.defaultColor,
                variant: TRTextVariant.headingMd,
                truncate: true,
              ),
            ),
            if (!phone) Expanded(child: _environment(false)),
            _icon(LucideIcons.x, l.commonCancel, () => Navigator.pop(context)),
          ],
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) {
              // Keep controls above the list fixed. In very short windows the body
              // scrolls as a unit instead of pushing actions behind the keyboard.
              final minHeight =
                  (phone ? 370.0 : 310.0) * MediaQuery.textScalerOf(context).scale(1).clamp(1, 3);
              final content = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.small,
                children: [
                  if (phone) _environment(true),
                  TRTabs(
                    value: _new ? 'new' : 'existing',
                    tabs: [
                      TRTabsTab(
                        value: 'existing',
                        label: l.projectExisting,
                        leading: const Icon(LucideIcons.folder),
                      ),
                      TRTabsTab(
                        value: 'new',
                        label: l.projectNewFolder,
                        leading: const Icon(LucideIcons.folderPlus),
                      ),
                    ],
                    onValueChange: (v) => setState(() {
                      _new = v == 'new';
                      _search.clear();
                      if (_dirs != null) _error = null;
                    }),
                  ),
                  if (_new)
                    TRTextField(
                      controller: _name,
                      placeholder: l.projectFolderName,
                      onChanged: (_) => setState(() => _error = _dirs == null ? _error : null),
                    )
                  else
                    TRTextField(
                      key: const ValueKey('folder-search'),
                      controller: _search,
                      placeholder: l.projectSearch,
                      onSubmitted: _submitSearch,
                      onChanged: (_) => setState(() {}),
                      suffix: _query.isEmpty
                          ? const Icon(LucideIcons.search)
                          : _icon(LucideIcons.x, l.commonCancel, () => setState(_search.clear)),
                    ),
                  _toolbar(),
                  Expanded(child: _list()),
                ],
              );
              if (box.maxHeight >= minHeight) return content;
              return SingleChildScrollView(
                child: SizedBox(height: minHeight, child: content),
              );
            },
          ),
        ),
        Row(
          spacing: TRSpacing.small,
          children: [
            Icon(issue == null ? LucideIcons.folderOpen : LucideIcons.circleAlert),
            Expanded(
              child: Tooltip(
                message: issue ?? target,
                child: TRText(
                  issue ?? (target.isEmpty ? l.projectFolder : target),
                  variant: TRTextVariant.bodySm,
                  color: issue == null ? TRTextColor.muted : TRTextColor.danger,
                  truncate: true,
                ),
              ),
            ),
          ],
        ),
        if (phone)
          action
        else
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: TRSpacing.medium,
            children: [
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: () => Navigator.pop(context),
                child: Text(l.commonCancel),
              ),
              action,
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final phone = constraints.maxWidth < 640;
      return PopScope<Project>(
        canPop: !_busy && (!phone || _history.isEmpty),
        onPopInvokedWithResult: (popped, result) {
          if (!popped && !_busy && _history.isNotEmpty) _browse(_history.removeLast(), remember: false);
        },
        child: Material(
          type: MaterialType.transparency,
          child: DefaultTextStyle.merge(
            style: TextStyle(color: context.tinyrackTheme.text),
            child: Padding(
              padding: MediaQuery.viewInsetsOf(context),
              child: AbsorbPointer(
                absorbing: _busy,
                child: phone
                    ? TRSurface(
                        child: Padding(padding: const EdgeInsets.all(TRSpacing.large), child: _body(true)),
                      )
                    : Center(
                        child: Padding(
                          padding: const EdgeInsets.all(TRSpacing.large),
                          child: SizedBox(
                            width: 580,
                            height: 580,
                            child: TRCard(
                              padding: TRCardPadding.lg,
                              semanticContainer: false,
                              child: _body(false),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
