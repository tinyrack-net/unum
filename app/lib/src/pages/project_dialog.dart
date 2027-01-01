import '../product_layout.dart' show AppGap;
import '../collection_viewport.dart';
import '../queries.dart';

import 'package:go_router/go_router.dart';

import '../router.dart' show Routes;
import 'settings_page.dart' show SettingsCategory;
import '../action_roles.dart';

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import '../shell_layout.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../loading.dart';
import '../session.dart';
import '../text_roles.dart';

class NewProjectDialog extends StatefulWidget {
  const NewProjectDialog({required this.session, super.key});
  final AppSession session;

  @override
  State<NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<NewProjectDialog> with CommandLane {
  final _search = TextEditingController();
  final _results = <String>[];
  final _scroll = ScrollController(keepScrollOffset: false);
  String? _cursor;
  Timer? _debounce;
  int _generation = 0;
  int _index = -1;
  bool _loading = false;
  bool _limited = false;
  String? _searchError;
  bool get _searching => _query.isNotEmpty && !_absolute;
  final _name = TextEditingController();
  final _history = <String>[];
  final _locations = <String, String>{};
  SharedPreferences? _prefs;
  List<EnvInfo>? _envs;
  EnvInfo? _env;
  final _homes = <String, String>{};
  static const _pageSize = 64;
  int? _total;
  final _pages = <int, List<String>>{};
  final _pending = <int>{};
  String? _pageError;
  bool _listingHidden = false;
  String _path = '';
  String? _error;
  bool _new = false;
  bool _hidden = false;
  bool _closing = false;
  bool get _busy => _closing || commandBusy;
  int _request = 0;

  late final _key = 'picker.${widget.session.preferenceScope}';
  String get _recentKey => '$_key.recent.${_env!.name}';
  bool get _windows => _env?.os == 'windows';
  String get _sep => _windows ? '\\' : '/';
  String get _home => _homes[_env?.name] ?? _env?.home ?? (_windows ? '' : '/');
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

  List<Project>? _registeredProjects;
  Project? _registered(String path) => (_registeredProjects ?? widget.session.projects)
      ?.where((p) => p.env == _env?.name && _canonical(p.path) == path)
      .firstOrNull;
  List<String> get _recent => _prefs?.getStringList(_recentKey) ?? [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _scroll.dispose();
    _search.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _envs = null;
      _env = null;
      _total = null;
      _path = '';
      _history.clear();
      _error = null;
    });
    try {
      if (widget.session.hasMoreProjects) {
        _registeredProjects = await widget.session.queries.fetch(Queries.projects);
        if (!mounted) return;
      }
      final envs = (await widget.session.fetchEnvironments()).where((e) => e.enabled).toList();
      if (!mounted) return;
      if (!widget.session.isDemo) _prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final last = _prefs?.getString(_key);
      final selected =
          envs.where((e) => e.name == last && e.state == 'connected').firstOrNull ??
          envs.where((e) => e.state == 'connected').firstOrNull ??
          envs.firstOrNull;
      setState(() => _envs = envs);
      if (selected != null) _pick(selected);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _pick(EnvInfo env) {
    if (_env != null && _total != null) _locations[_env!.name] = _path;
    _env = env;
    _history.clear();
    _browse(_locations[env.name] ?? _home, remember: false);
  }

  Future<void> _browse(String path, {bool remember = true, bool preserveInput = false}) async {
    final env = _env!;
    final request = ++_request;
    if (!preserveInput) FocusScope.of(context).unfocus();
    setState(() {
      if (remember && path != _path) _history.add(_path);
      if (!preserveInput) _search.clear();
      _resetResults();
      _new = false;
      _name.clear();
      _path = path;
      _listingHidden = _hidden;
      _pages.clear();
      _pending.clear();
      _pageError = null;
      _total = null;
      _error = null;
    });
    if (env.state != 'connected') return;
    try {
      if (env.wsl != null && !_homes.containsKey(env.name)) {
        final home = await widget.session.api.envHome(env.name);
        if (!mounted || request != _request) return;
        _homes[env.name] = home;
        setState(() => _path = path = home);
      }
      await _loadPage(0);
    } on ApiException catch (e) {
      if (mounted && request == _request) setState(() => _error = e.message);
    }
  }

  Future<void> _loadPage(int offset) async {
    if (!_pending.add(offset)) return;
    final request = _request;
    try {
      final page = await widget.session.api.envDirPage(
        _env!.name,
        _path,
        offset: offset,
        limit: _pageSize,
        hidden: _listingHidden,
      );
      if (!mounted || request != _request) return;
      setState(() {
        // Directory contents can change between requests.
        if (_total != page.total) _pages.clear();
        _total = page.total;
        _pages[offset] = page.names;
        if (_pages.length > 12) _pages.remove(_pages.keys.first);
      });
    } on ApiException catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        if (_total == null) {
          _error = e.message;
        } else {
          _pageError = e.message;
        }
      });
    } finally {
      if (request == _request) _pending.remove(offset);
    }
  }

  Widget _folderRow(int index) {
    final offset = index - index % _pageSize;
    final name = _pages[offset]?[index - offset];
    if (name != null) return _row(_join(_path, name));
    // One request per page even if several rows enter the viewport together.
    // Cap concurrent scans during a fast scrollbar drag. Completing a page
    // rebuilds the current viewport, not a queue of obsolete positions.
    if (_pageError == null && _pending.length < 2 && !_pending.contains(offset)) _loadPage(offset);
    return const LoadingRegion(
      child: TRNavigationRow(alignToControl: true, leading: Icon(LucideIcons.folder), label: LoadingLine(.5)),
    );
  }

  void _submitSearch(String value) {
    if (_absolute) {
      final path = _query == '~'
          ? _home
          : _query.startsWith('~/')
          ? _join(_home, _query.substring(2))
          : _query;
      _browse(_canonical(path));
    } else if (_results.isNotEmpty) {
      _browse(_results[_index < 0 ? 0 : _index]);
    }
  }

  void _resetResults() {
    _generation++;
    _debounce?.cancel();
    _cursor = null;
    _results.clear();
    _index = -1;
    _loading = false;
    _limited = false;
    _searchError = null;
  }

  void _changed() {
    if (!_searching && _listingHidden != _hidden && _env != null) {
      _browse(_path, remember: false, preserveInput: true);
      return;
    }
    setState(() {
      _resetResults();
      if (!_searching || _env == null) return;
      _loading = true;
      final id = _generation;
      _debounce = Timer(const Duration(milliseconds: 250), () => _find(id));
    });
  }

  Future<void> _find(int id) async {
    final query = _query.toLowerCase();
    int rank(String path) {
      final name = _base(path).toLowerCase();
      return name == query
          ? 0
          : name.startsWith(query)
          ? 1
          : 2;
    }

    try {
      final page = await widget.session.api.searchDirs(_env!.name, query, _hidden, _cursor);
      if (!mounted || id != _generation) return;
      setState(() {
        _cursor = page.cursor;
        _results.addAll(page.paths);
        if (_index < 0 && (!_scroll.hasClients || _scroll.offset == 0)) {
          _results.sort((a, b) {
            final r = rank(a).compareTo(rank(b));
            return r == 0 ? a.compareTo(b) : r;
          });
        }
        _limited = page.truncated;
        _loading = false;
      });
    } on ApiException catch (e) {
      if (mounted && id == _generation) {
        setState(() {
          _loading = false;
          _searchError = e.message;
        });
      }
    }
  }

  void _more() {
    if (_loading || _cursor == null) return;
    // A lost response may already have consumed a one-shot cursor.
    if (_searchError != null) {
      _changed();
      return;
    }
    setState(() {
      _loading = true;
      _searchError = null;
    });
    _find(_generation);
  }

  void _toggleHidden() {
    setState(() => _hidden = !_hidden);
    _changed();
  }

  void _creating(bool value) {
    setState(() {
      _new = value;
      _name.clear();
      _error = null;
    });
  }

  KeyEventResult _keyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (_busy) return KeyEventResult.handled;
      if (!_new && _query.isNotEmpty) {
        _search.clear();
        _changed();
      } else if (_new && _folder.isEmpty) {
        _creating(false);
      } else {
        Navigator.maybePop(context);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown && _cursor != null && _index == _results.length - 1) {
      _more();
      return KeyEventResult.handled;
    }
    if (_results.isEmpty || (key != LogicalKeyboardKey.arrowDown && key != LogicalKeyboardKey.arrowUp)) {
      return KeyEventResult.ignored;
    }
    setState(
      () => _index = (_index + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)).clamp(0, _results.length - 1),
    );
    if (_scroll.hasClients) {
      final pos = _scroll.position;
      final extent = (pos.maxScrollExtent + pos.viewportDimension) / _results.length;
      final top = extent * _index;
      _scroll.jumpTo(
        pos.pixels.clamp(
          (top + extent - pos.viewportDimension).clamp(0, pos.maxScrollExtent),
          top.clamp(0, pos.maxScrollExtent),
        ),
      );
    }
    return KeyEventResult.handled;
  }

  String? get _problem {
    if (!_new || _env == null) return null;
    if (!_env!.createDir) return context.l10n.projectUpdate;
    if (_folder == '.' ||
        _folder == '..' ||
        _folder.contains(RegExp(r'[/\\\x00]')) ||
        _folder.runes.length > 80) {
      return context.l10n.projectInvalid;
    }
    if (_pages.values.any((page) => page.contains(_folder))) return context.l10n.projectExists;
    return null;
  }

  Future<void> _open() async {
    if (_closing) return;
    await runCommand(() async {
      final env = _env!.name;
      final name = _new ? _folder : String.fromCharCodes(_base(_path).runes.take(80));
      try {
        final existing = _new ? null : _registered(_path);
        final project =
            existing ??
            await widget.session.createProject(name: name, env: env, path: _path, createFolder: _new);
        if (!mounted) return;
        final recent = {project.path, ..._recent}.take(5).toList();
        _prefs?.setString(_key, env);
        _prefs?.setStringList(_recentKey, recent);
        _closing = true;
        Navigator.pop(context, project);
      } on ApiException catch (e) {
        if (mounted) setState(() => _error = e.message);
      }
    }, onStart: () => _error = null);
  }

  Widget _icon(IconData icon, String label, VoidCallback? action) =>
      TRIconButton(icon: Icon(icon), label: label, appearance: AppAction.auxiliary, onPressed: action);

  Widget _environment() {
    final l = context.l10n;
    return TRSelect<String>.controlled(
      width: double.infinity,
      leadingIcon: LucideIcons.monitor,
      enabled: !_new && _env != null,
      placeholder: l.projectEnvironment,
      value: _env?.name,
      presentation: TRSelectPresentation.adaptive(context),
      items: [
        for (final e in _envs ?? <EnvInfo>[])
          TRSelectItem(
            value: e.name,
            label: e.wsl != null
                ? e.displayName
                : e.displayName == e.name
                ? e.name
                : '${e.displayName} (${e.name})',
            description: e.state == 'connected' ? e.os : l.projectOffline,
            enabled: e.state == 'connected',
          ),
      ],
      onValueChange: (v) => _pick(_envs!.firstWhere((e) => e.name == v)),
    );
  }

  Widget _toolbar(bool phone) {
    final l = context.l10n;
    final parents = <String>[];
    for (String? p = _path; p != null; p = _parent(p)) {
      parents.add(p);
      if (p == _home) break;
    }
    final chain = parents.reversed.toList();
    String title(String p) => p.isEmpty
        ? l.projectDrives
        : p == _home && (_env?.home != null || _env?.wsl != null)
        ? l.projectHome
        : _base(p);
    final atHome = chain.first == _home;
    final crumbs = atHome && chain.length > 1 ? chain.skip(1).toList() : chain;
    final canBrowse = _env?.state == 'connected' && !_new;
    return Row(
      children: [
        _icon(
          LucideIcons.arrowLeft,
          l.projectBack,
          !canBrowse
              ? null
              : _query.isNotEmpty
              ? () {
                  _search.clear();
                  _changed();
                }
              : _history.isEmpty
              ? null
              : () => _browse(_history.removeLast(), remember: false),
        ),
        _icon(
          LucideIcons.arrowUp,
          l.projectUp,
          !canBrowse || _searching || _parent(_path) == null ? null : () => _browse(_parent(_path)!),
        ),
        _icon(LucideIcons.house, l.projectHome, canBrowse ? () => _browse(_home) : null),
        Expanded(
          child: _searching
              ? AppText.support(phone ? l.projectHome : l.projectSearchHome, truncate: true)
              : LayoutBuilder(
                  builder: (context, box) {
                    final fold =
                        crumbs.length > 1 && (crumbs.length > 2 || box.maxWidth < TRMeasurements.measureMd);
                    final visible = fold ? [crumbs.last] : crumbs;
                    const arrow = Icon(LucideIcons.chevronRight, size: ShellLayout.breadcrumbChevron);
                    return Row(
                      children: [
                        if (fold &&
                            box.maxWidth >
                                TRControlMetrics.heightOf(TRUiDensityScope.resolveSize(context, null)))
                          TRMenu.icon(
                            icon: const Icon(LucideIcons.ellipsis),
                            label: l.projectParents,
                            enabled: canBrowse,
                            menuChildren: [
                              for (final p in crumbs.take(crumbs.length - 1))
                                TRMenuItem(onPressed: () => _browse(p), child: Text(title(p))),
                            ],
                          ),
                        Expanded(
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              reverse: true,
                              child: Row(
                                children: [
                                  if (fold || atHome && chain.length > 1)
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        arrow,
                                        SizedBox(width: AppGap.of(context).inline),
                                      ],
                                    ),
                                  TRBreadcrumbs(
                                    separator: arrow,
                                    items: [
                                      for (final p in visible)
                                        TRBreadcrumbsItem(
                                          label: title(p),
                                          onTap: !canBrowse || p == _path ? null : () => _browse(p),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
        ),
        _icon(
          LucideIcons.folderPlus,
          l.projectNewFolder,
          !canBrowse || _total == null || _query.isNotEmpty || _path.isEmpty ? null : () => _creating(true),
        ),
        _icon(
          _hidden ? LucideIcons.eyeOff : LucideIcons.eye,
          _hidden ? l.projectHide : l.projectHidden,
          canBrowse ? _toggleHidden : null,
        ),
      ],
    );
  }

  Widget _highlight(String value, {bool path = false}) {
    final match = RegExp(
      RegExp.escape(_windows ? _query.replaceAll('/', _sep) : _query),
      caseSensitive: false,
      unicode: true,
    ).firstMatch(value);
    final span = TextSpan(
      children: match == null
          ? [TextSpan(text: value)]
          : [
              TextSpan(text: value.substring(0, match.start)),
              TextSpan(
                text: match.group(0),
                style: TextStyle(fontWeight: TRTypography.bold, color: context.tinyrackTheme.text),
              ),
              TextSpan(text: value.substring(match.end)),
            ],
    );
    if (!path) return Text.rich(span, maxLines: 1, overflow: TextOverflow.ellipsis);
    // Preserve both the root and the matching leaf on narrow screens.
    return LayoutBuilder(
      builder: (context, box) {
        final style = DefaultTextStyle.of(context).style;
        final measure = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        );
        bool fits(InlineSpan s) {
          measure.text = TextSpan(style: style, children: [s]);
          measure.layout();
          return measure.width <= box.maxWidth;
        }

        try {
          if (fits(span)) return Text.rich(span, maxLines: 1);
          final parts = value.split(_sep);
          for (var i = 2; i < parts.length; i++) {
            final short = [parts.first, '…', ...parts.skip(i)].join(_sep);
            if (fits(
              TextSpan(
                text: short,
                style: const TextStyle(fontWeight: TRTypography.bold),
              ),
            )) {
              return Semantics(label: value, excludeSemantics: true, child: _highlight(short));
            }
          }
          return Text.rich(span, maxLines: 1, overflow: TextOverflow.ellipsis);
        } finally {
          measure.dispose();
        }
      },
    );
  }

  Widget _list() {
    final l = context.l10n;
    if (_envs?.isEmpty == true ||
        (_env != null && _env!.state != 'connected') ||
        (_total == null && _error != null)) {
      return Center(
        child: SingleChildScrollView(
          child: TRFlowColumn.group(
            mainAxisSize: MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              TRText(_error ?? (_env == null ? l.projectConnectEnvironment : l.projectReconnectEnvironment)),
              if (_error == null)
                TRButton(
                  intent: AppAction.commit,
                  onPressed: () {
                    final router = GoRouter.of(context);
                    Navigator.pop(context);
                    router.go(Routes.settingsCategory(SettingsCategory.environments));
                  },
                  child: Text(l.settingsEnvironments),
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
    if (_total == null) {
      return const LoadingRegion(
        child: SingleChildScrollView(
          child: LoadingRows(
            alignToControl: true,
            leading: Icon(LucideIcons.folder),
            widths: [.45, .64, .3, .5],
          ),
        ),
      );
    }
    if (_searching && _results.isEmpty && _loading) {
      return const LoadingRegion(
        child: SingleChildScrollView(
          child: LoadingRows(
            alignToControl: true,
            description: true,
            leading: Icon(LucideIcons.folder),
            widths: [.6, .4, .7],
          ),
        ),
      );
    }
    if (_searching && _results.isEmpty && _cursor == null && (_searchError != null || _limited)) {
      return Center(child: TRText(_searchError ?? l.projectLimited));
    }
    final recent = _path == _home && _query.isEmpty
        ? _recent
              .where((p) => p != _path && (_hidden || !p.split(_sep).any((s) => s.startsWith('.'))))
              .toList()
        : <String>[];
    final count = _searching ? _results.length : _total!;
    if (count == 0 && recent.isEmpty && _cursor == null) {
      return Center(child: AppText.secondary(_query.isEmpty ? l.projectNoFoldersHere : l.projectNoMatch));
    }
    Widget spaced(Widget row) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        row,
        SizedBox(height: AppGap.of(context).caption),
      ],
    );
    Widget item(BuildContext context, int i) =>
        spaced(_searching ? _row(_results[i], index: i) : _folderRow(i));
    return CollectionContinuation(
      next: _searchError == null ? _more : null,
      controller: _scroll,
      child: CustomScrollView(
        key: ValueKey((_env!.name, _path, _query, _hidden)),
        controller: _scroll,
        slivers: [
          if (recent.isNotEmpty)
            SliverToBoxAdapter(
              child: spaced(
                TRNavigationGroup(
                  children: [
                    AppText.hintLabel(l.projectRecent),
                    for (final path in recent) _row(path, recent: true),
                    AppText.hintLabel(l.projectFolder),
                  ],
                ),
              ),
            ),
          if (!_searching && count > _pageSize)
            SliverPrototypeExtentList.builder(
              prototypeItem: spaced(
                const TRNavigationRow(
                  alignToControl: true,
                  label: Text(' '),
                  leading: Icon(LucideIcons.folder),
                ),
              ),
              itemCount: count,
              itemBuilder: item,
            )
          else
            SliverList.builder(itemCount: count, itemBuilder: item),
          if (_cursor != null)
            SliverToBoxAdapter(
              child: TRNavigationGroup(
                children: [
                  TRNavigationRow(
                    disclosure: false,
                    trailing: _loading ? const TRSpinner(uiSize: TRVisualSize.sm) : null,
                    onPressed: _loading ? null : _more,
                    label: Text(_searchError == null ? l.commonLoadMore : l.routerRetry),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _row(String path, {bool recent = false, int? index}) => TRNavigationRow(
    alignToControl: true,
    selected: _searching && _index == index,
    leading: Icon(recent ? LucideIcons.history : LucideIcons.folder),
    label: _searching
        ? _highlight(_base(path))
        : Text(_base(path), maxLines: 1, overflow: TextOverflow.ellipsis),
    description: recent || _searching
        ? TRTooltip(
            message: path,
            child: _searching
                ? _highlight(path, path: true)
                : Text(path, maxLines: 1, overflow: TextOverflow.ellipsis),
          )
        : null,
    onPressed: _new ? null : () => _browse(path),
  );

  Widget _body(bool phone) {
    final l = context.l10n;
    final unavailable = _envs != null && _env?.state != 'connected';
    final issue = _problem ?? (_total == null ? null : _error ?? _pageError);
    final ready =
        _total != null &&
        _path.isNotEmpty &&
        _query.isEmpty &&
        (!_new || (_folder.isNotEmpty && _problem == null));
    final label = _new
        ? l.projectMake
        : _env != null && _registered(_path) != null
        ? l.projectGo
        : l.projectOpen;
    final action = TRButton(
      intent: AppAction.commit,
      loading: _busy,
      onPressed: ready && !_busy ? _open : null,
      child: Text(label),
    );
    final target = _new ? _join(_path, _folder) : _path;
    final status = _searching
        ? _searchError ?? (_limited ? l.projectLimited : _home)
        : issue ?? (target.isEmpty ? l.projectFolder : target);
    return TRFlowColumn.group(
      mainAxisSize: MainAxisSize.max,
      children: [
        Row(
          spacing: AppGap.of(context).inline,
          children: [
            if (phone)
              TRIconButton(
                icon: const BackButtonIcon(),
                label: l.commonBack,
                appearance: AppAction.auxiliary,
                onPressed: () => Navigator.maybePop(context),
              ),
            Expanded(child: AppText.dialogTitle(l.homeNewProject, truncate: true)),
            if (!phone && !unavailable) Expanded(child: _environment()),
            if (!phone) _icon(LucideIcons.x, l.commonCancel, () => Navigator.maybePop(context)),
          ],
        ),
        if (unavailable)
          Expanded(child: _list())
        else ...[
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                // Keep controls above the list fixed. In very short windows the body
                // scrolls as a unit instead of pushing actions behind the keyboard.
                final minHeight =
                    (phone ? TRMeasurements.measureXl : TRMeasurements.overlayWidthSm) *
                    MediaQuery.textScalerOf(context).scale(TRTypography.labelSize) /
                    TRTypography.labelSize;
                final content = TRFlowColumn.related(
                  mainAxisSize: MainAxisSize.max,
                  children: [
                    if (phone) _environment(),
                    TRTextField(
                      key: const ValueKey('folder-search'),
                      textInputAction: TextInputAction.search,
                      controller: _search,
                      enabled: !_new && _env?.state == 'connected',
                      placeholder: l.projectSearch,
                      leadingIcon: LucideIcons.search,
                      onSubmitted: _submitSearch,
                      onChanged: (_) => _changed(),
                      trailingAction: _query.isEmpty
                          ? null
                          : TRFieldAction(
                              icon: LucideIcons.x,
                              label: l.commonCancel,
                              onPressed: () {
                                _search.clear();
                                _changed();
                              },
                            ),
                    ),
                    _toolbar(phone),
                    if (_new)
                      Row(
                        children: [
                          Expanded(
                            child: TRTextField(
                              autofocus: true,
                              controller: _name,
                              leadingIcon: LucideIcons.folder,
                              placeholder: l.projectFolderName,
                              onChanged: (_) => setState(() => _error = null),
                              onSubmitted: (_) => FocusScope.of(context).unfocus(),
                            ),
                          ),
                          _icon(LucideIcons.x, l.projectCancelNew, () => _creating(false)),
                        ],
                      ),
                    Expanded(child: _list()),
                    if (!_searching && _pageError != null)
                      TRNavigationRow(
                        disclosure: false,
                        onPressed: () => setState(() => _pageError = null),
                        label: Text(l.routerRetry),
                      ),
                  ],
                );
                if (box.maxHeight >= minHeight) return content;
                return SingleChildScrollView(
                  child: SizedBox(height: minHeight, child: content),
                );
              },
            ),
          ),
          const TRSeparator(),
          // The fixed status region is separate from the scrolling folder list.
          Semantics(
            container: true,
            liveRegion: issue != null || _searchError != null,
            child: TRNavigationRow.staticContent(
              leading: Icon(
                (_searching ? _searchError : issue) != null
                    ? LucideIcons.circleAlert
                    : _searching
                    ? LucideIcons.search
                    : LucideIcons.folderOpen,
              ),
              label: TRTooltip(
                message: status,
                child: AppText.status(
                  status,
                  failed: (_searching ? _searchError : issue) != null,
                  truncate: true,
                ),
              ),
            ),
          ),
          if (phone)
            action
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: AppGap.of(context).group,
              children: [
                TRButton(
                  appearance: AppAction.cancel,
                  onPressed: () => Navigator.maybePop(context),
                  child: Text(l.commonCancel),
                ),
                action,
              ],
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final phone = TRAdaptiveWidthClass.fromWidth(constraints.maxWidth) == TRAdaptiveWidthClass.compact;
      final dirty = _new && _folder.isNotEmpty;
      return PopScope<Project>(
        canPop: !_busy && !dirty && (!phone || _history.isEmpty),
        onPopInvokedWithResult: (popped, result) async {
          if (popped || _busy) return;
          if (dirty) {
            if (await confirmDiscard(context) && context.mounted) Navigator.pop(context);
          } else if (phone && _history.isNotEmpty) {
            _browse(_history.removeLast(), remember: false);
          }
        },
        child: TRSurface.overlay(
          child: Focus(
            onKeyEvent: _keyEvent,
            child: DefaultTextStyle.merge(
              style: TextStyle(color: context.tinyrackTheme.text),
              child: AbsorbPointer(
                absorbing: _busy,
                child: phone
                    ? TRSurface(
                        child: Padding(
                          padding: const EdgeInsets.all(TRLayoutGap.pageInset),
                          child: _body(true),
                        ),
                      )
                    : Center(
                        child: Padding(
                          padding: const EdgeInsets.all(TRLayoutGap.pageInset),
                          child: SizedBox(
                            width: TRMeasurements.overlayWidthLg,
                            height: TRMeasurements.overlayWidthLg,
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
