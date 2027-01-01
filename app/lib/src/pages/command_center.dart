part of 'home_shell.dart';

/// Resolve on demand: a covered route or a pending user request must not
/// expose the underlying chat's controls to the shell.
typedef ChatCommands =
    ({VoidCallback focus, VoidCallback? attach, VoidCallback? model, VoidCallback? stop})? Function();

enum _Group { command, settings }

bool get _apple =>
    defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;

class _Binding {
  const _Binding(this.key, {this.shift = false, this.mod = true});
  final LogicalKeyboardKey key;
  final bool shift, mod;

  String get label => [
    if (mod) _apple ? '⌘' : 'Ctrl',
    if (shift && mod) _apple ? '⇧' : 'Shift',
    if (!mod && shift) '?' else if (key == LogicalKeyboardKey.escape) 'Esc' else key.keyLabel.toUpperCase(),
  ].join(_apple ? ' ' : '+');

  bool matches(KeyEvent event) {
    final h = HardwareKeyboard.instance;
    return event.logicalKey == key &&
        !h.isAltPressed &&
        h.isShiftPressed == shift &&
        h.isControlPressed == (mod && !_apple) &&
        h.isMetaPressed == (mod && _apple);
  }
}

const _newChatKey = kIsWeb
    ? _Binding(LogicalKeyboardKey.keyU, shift: true)
    : _Binding(LogicalKeyboardKey.keyN);
const _settingsKey = _Binding(LogicalKeyboardKey.comma);
const _paletteKey = _Binding(LogicalKeyboardKey.keyK);
const _helpKey = _Binding(LogicalKeyboardKey.slash, shift: true, mod: false);

class _Command {
  const _Command(
    this.title,
    this.icon,
    this.run, {
    this.binding,
    this.menu,
    this.group = _Group.command,
    this.prefix,
    this.category,
  });
  final String title;
  final IconData icon;
  final VoidCallback run;
  final _Binding? binding;
  final WindowSection? menu;
  final _Group group;
  final String? prefix;
  final SettingsCategory? category;
}

extension _CommandCenter on _HomeShellState {
  List<_Command> _actions() {
    final l = context.l10n;
    final path = Uri.parse(widget.location).pathSegments;
    final session = widget.session;
    final project = switch (path) {
      ['p', final id] => id,
      ['c', final id] => session.conversations?.where((c) => c.id == id).firstOrNull?.project,
      _ => null,
    };
    final resolve = widget.settings == null ? _chats.where((read) => read() != null).firstOrNull : null;
    final chat = resolve?.call();
    return [
      _Command(
        l.commonSearch,
        LucideIcons.search,
        _showCenter,
        binding: _paletteKey,
        menu: WindowSection.view,
      ),
      _Command(
        l.chatNewConversation,
        LucideIcons.squarePen,
        () => _go(project == null ? Routes.chat : Routes.project(project)),
        menu: WindowSection.file,
        binding: _newChatKey,
      ),
      _Command(
        l.commandGlobal,
        LucideIcons.messageSquare,
        () => _go(Routes.chat),
        menu: WindowSection.file,
        binding: kIsWeb ? null : const _Binding(LogicalKeyboardKey.keyN, shift: true),
      ),
      _Command(
        l.commandChat,
        LucideIcons.messagesSquare,
        () => _showCenter('#'),
        prefix: '#',
        menu: WindowSection.file,
        binding: kIsWeb ? null : const _Binding(LogicalKeyboardKey.keyP),
      ),
      _Command(
        l.commandProject,
        LucideIcons.folderOpen,
        () => _showCenter('@'),
        prefix: '@',
        menu: WindowSection.file,
        binding: kIsWeb ? null : const _Binding(LogicalKeyboardKey.keyO),
      ),
      if (chat != null)
        _Command(
          l.commandFocus,
          LucideIcons.textCursorInput,
          () => resolve?.call()?.focus(),
          binding: kIsWeb
              ? const _Binding(LogicalKeyboardKey.keyL, shift: true)
              : const _Binding(LogicalKeyboardKey.keyL),
        ),
      if (chat?.attach != null)
        _Command(
          l.chatAttach,
          LucideIcons.paperclip,
          () => resolve?.call()?.attach?.call(),
          binding: kIsWeb ? null : const _Binding(LogicalKeyboardKey.keyU, shift: true),
        ),
      if (chat?.model != null)
        _Command(
          l.modelChoose,
          LucideIcons.cpu,
          () => resolve?.call()?.model?.call(),
          binding: const _Binding(LogicalKeyboardKey.slash),
        ),
      if (chat?.stop != null)
        _Command(
          l.chatStop,
          LucideIcons.square,
          () => resolve?.call()?.stop?.call(),
          binding: const _Binding(LogicalKeyboardKey.escape, mod: false),
        ),
      if (widget.settings == null)
        _Command(
          l.homeToggleSidebar,
          LucideIcons.panelLeft,
          _mobile(context) ? _shell.toggleMobileNavigation : _shell.toggleSidebar,
          menu: WindowSection.view,
          binding: const _Binding(LogicalKeyboardKey.keyB),
        ),
      _Command(
        l.settingsTitle,
        LucideIcons.settings,
        () => _go(Routes.settings),
        binding: _settingsKey,
        menu: WindowSection.file,
      ),
      _Command(
        l.commandShortcuts,
        LucideIcons.keyboard,
        () => _showCenter('?'),
        prefix: '?',
        menu: WindowSection.help,
        binding: _helpKey,
      ),
      for (final (route, icon, title) in [
        (Routes.notes, LucideIcons.notebook, l.notesTitle),
        (Routes.capsules, LucideIcons.blocks, l.settingsCapsules),
        (Routes.files, LucideIcons.folder, l.settingsFiles),
        (Routes.schedules, LucideIcons.calendarClock, l.schedulesTitle),
      ])
        _Command(
          title,
          icon,
          () => _go(route),
          menu: WindowSection.view,
          binding: kIsWeb
              ? null
              : _Binding(switch (route) {
                  Routes.notes => LogicalKeyboardKey.digit1,
                  Routes.files => LogicalKeyboardKey.digit2,
                  Routes.capsules => LogicalKeyboardKey.digit4,
                  _ => LogicalKeyboardKey.digit3,
                }),
        ),
      for (final category in SettingsCategory.destinations)
        if (category != SettingsCategory.users &&
            (category != SettingsCategory.developer || session.developer))
          _Command(
            category.label(l),
            category.icon,
            () => _go(
              category == SettingsCategory.archive
                  ? Routes.viewer(category)
                  : Routes.settingsCategory(category),
            ),
            group: _Group.settings,
            category: category,
            menu: category == SettingsCategory.about ? WindowSection.help : null,
            binding: category == SettingsCategory.archive && !kIsWeb
                ? const _Binding(LogicalKeyboardKey.keyY)
                : null,
          ),
    ];
  }

  bool get _canRunMenu =>
      mounted &&
      widget.session.stage == AppStage.ready &&
      !_shell.mobileOpen &&
      ModalRoute.isCurrentOf(context) != false;

  List<WindowCommand> _windowCommands(WindowSection section) {
    final enabled = _canRunMenu;
    final location = widget.location;
    return [
      for (final action in _actions().where((a) => a.menu == section))
        (
          label: action.title,
          shortcut: switch (action.binding) {
            final b? => SingleActivator(b.key, control: b.mod, shift: b.shift),
            null => null,
          },
          run: enabled
              ? () {
                  if (_canRunMenu && widget.location == location) action.run();
                }
              : null,
        ),
    ];
  }

  KeyEventResult _dispatchKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _shell.mobileOpen || ModalRoute.of(context)?.isCurrent == false) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final h = HardwareKeyboard.instance;
    if (!h.isControlPressed &&
        !h.isMetaPressed &&
        key != LogicalKeyboardKey.escape &&
        !_helpKey.matches(event)) {
      return KeyEventResult.ignored;
    }
    final editor = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>();
    if (editor != null && (editor.widget.controller.value.composing.isValid || _helpKey.matches(event))) {
      return KeyEventResult.ignored;
    }
    for (final action in _actions()) {
      if (action.binding?.matches(event) == true) {
        action.run();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _searchFromSidebar() {
    if (!_shell.mobileOpen) {
      _showCenter();
      return;
    }
    final nav = Navigator.of(context, rootNavigator: true);
    nav.pop();
    afterOverlayPop(nav, () {
      if (mounted) _showCenter();
    });
  }

  Future<void> _showCenter([String prefix = '']) async {
    final session = widget.session;
    final config = session.config;
    final location = widget.location;
    final nav = Navigator.of(context, rootNavigator: true);
    final args = _SearchArgs(_actions(), prefix);
    final selected = _mobile(context)
        ? await context.push<_Command>(Routes.search, extra: args)
        : await showTRDialog<_Command>(
            context: context,
            builder: (_) => _SearchCommands(session, args, mobile: false),
          );
    if (!mounted || selected == null) return;
    afterOverlayPop(nav, () {
      if (mounted && widget.session == session && session.config == config && widget.location == location) {
        selected.run();
      }
    });
  }
}

class _SearchArgs {
  const _SearchArgs(this.actions, this.prefix);
  final List<_Command> actions;
  final String prefix;
}

// Query text stays in the page, never in browser history or a deep link.
Widget searchPage(AppSession session, Object? extra) =>
    _SearchCommands(session, extra is _SearchArgs ? extra : const _SearchArgs([], ''), mobile: true);

class _SearchCommands extends StatefulWidget {
  const _SearchCommands(this.session, this.args, {required this.mobile});
  final AppSession session;
  final _SearchArgs args;
  final bool mobile;
  @override
  State<_SearchCommands> createState() => _SearchCommandsState();
}

const _prefixes = {'@': 'project', '#': 'chat', '>': 'command', ':': 'settings', '?': 'help'};
const _icons = {
  'chat': LucideIcons.messageSquare,
  'note': LucideIcons.notebook,
  'file': LucideIcons.file,
  'project': LucideIcons.folder,
  'capsule': LucideIcons.blocks,
  'skill': LucideIcons.bookOpenText,
  'schedule': LucideIcons.calendarClock,
  'env': LucideIcons.server,
  'mcp': LucideIcons.plug,
};

typedef _SearchGroup = ({
  int first,
  int slot,
  Widget heading,
  Widget Function(int) build,
  void Function(int) open,
});

class _SearchCommandsState extends State<_SearchCommands> with CommandLane {
  late final _query = TextEditingController(text: widget.args.prefix);
  final _focus = FocusNode();
  final _list = GlobalKey();
  final _scroll = ScrollController(keepScrollOffset: false);
  String _scope = 'all', _term = '';
  int _index = 0, _epoch = 0;
  Timer? _timer;
  // During a desktop refresh, render the last completed query but never activate it.
  ({String term, String scope})? _previous;
  bool _showProgress = false;
  bool _searchPending = false, _failed = false;
  var _items = <SearchHit>[];
  List<String> _more = const [];

  void _clearPage() {
    _items = <SearchHit>[];
    _more = const [];
  }

  bool get _home => _scope == 'all' && _term.isEmpty;
  AppSession get session => widget.session;
  late final _store = session.drafts;

  @override
  void initState() {
    super.initState();
    _refresh(immediate: true);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _focus.dispose();
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _refresh({String? tab, bool immediate = false}) {
    _timer?.cancel();
    _epoch++;
    final previous = _previous ?? (term: _term, scope: _scope);
    final text = _query.text.trim();
    final prefix = text.isEmpty ? null : _prefixes[text[0]];
    _scope = tab ?? prefix ?? (_prefixes.containsKey(_previousPrefix) ? 'all' : _scope);
    _previousPrefix = prefix == null ? '' : text[0];
    _term = prefix == null ? text : text.substring(1).trim();
    _index = 0;
    _failed = false;
    _showProgress = false;
    _searchPending = !_home && (_scope == 'all' || _icons.containsKey(_scope));
    _previous = !widget.mobile && _searchPending ? previous : null;
    if (_previous == null) _clearPage();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    if (_searchPending) _timer = Timer(immediate ? Duration.zero : const Duration(milliseconds: 200), _fetch);
  }

  String _previousPrefix = '';

  void _next() {
    if (_searchPending || !_more.contains(_scope)) return;
    _fetch();
  }

  Future<void> _fetch() async {
    final version = ++_epoch;
    // Debouncing and fast responses should not flash a spinner.
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 150), () {
      if (mounted && _searchPending && version == _epoch) setState(() => _showProgress = true);
    });
    final config = session.config;
    setState(() {
      _showProgress = false;
      _searchPending = true;
      _failed = false;
    });
    try {
      final page = await session.api.search(
        _term,
        scope: _scope,
        offset: _previous == null ? _items.length : 0,
      );
      if (!mounted || version != _epoch || session.config != config) return;
      setState(() {
        _searchPending = false;
        if (_previous != null) _clearPage();
        _items.addAll(page.items);
        _more = page.more;
        _previous = null;
      });
    } catch (_) {
      if (mounted && version == _epoch) {
        setState(() {
          _searchPending = false;
          if (_previous != null) _clearPage();
          _previous = null;
          _failed = true;
        });
      }
    }
  }

  void _setText(String value, {String? tab}) {
    _query.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    setState(() => _refresh(tab: tab, immediate: true));
    _focus.requestFocus();
  }

  void _selectScope(String scope) => _setText(_term, tab: scope);
  void _close([_Command? action]) {
    if (widget.mobile) {
      if (context.canPop()) {
        context.pop(action);
      } else {
        context.go(Routes.chat);
      }
    } else {
      Navigator.pop(context, action);
    }
  }

  void _remember() {
    if (_term.isEmpty || _term.runes.length > 256) return;
    _store.saveSearches([_term, ..._store.recentSearches.where((s) => s != _term)]);
  }

  Future<void> _open(SearchHit hit) => runCommand(() async {
    _remember();
    _focus.unfocus();
    if (hit.kind == 'file') {
      try {
        final t = await session.api.fileDetail(hit.id);
        if (mounted) viewFile(context, FileSource.attachment(session.api, t.file, transfer: t));
      } catch (_) {
        if (mounted) {
          TRToast.show(context, message: context.l10n.searchFailure, variant: TRStatusVariant.danger);
        }
      }
      return;
    }
    final route = switch (hit.kind) {
      'chat' => Routes.conversation(hit.id) + (hit.index == null ? '' : '?match=${hit.index}'),
      'project' => Routes.project(hit.id),
      'note' => Routes.note(hit.id, hit.project),
      'skill' => Routes.skill(hit.id),
      'schedule' => Routes.schedule(hit.id),
      'capsule' => Routes.capsule(hit.id),
      'env' => Routes.settingsCategory(SettingsCategory.environments),
      'mcp' => Routes.detail(SettingsCategory.mcp, hit.id),
      _ => null,
    };
    if (route == null) return;
    final router = GoRouter.of(context);
    final launch = hit.kind == 'capsule' ? CapsuleLaunch(hit.id, null) : null;
    if (widget.mobile) {
      // Stay on the search navigator: pushing the main shell here would
      // mount its global navigation keys twice and lose the search state.
      await context.push<void>('${Routes.search}$route', extra: launch);
    } else {
      _close(
        _Command(hit.title, _icons[hit.kind]!, () {
          if (launch != null) {
            router.push<void>(route, extra: launch);
          } else {
            router.go(route);
          }
        }),
      );
    }
  });

  void _run(_Command entry) {
    if (entry.prefix case final prefix?) {
      _setText(prefix);
      return;
    }
    if (entry.binding == _paletteKey) {
      _setText('', tab: 'all');
      return;
    }
    _remember();
    if (widget.mobile && entry.category != null) {
      _focus.unfocus();
      context.push('${Routes.search}${Routes.settingsCategory(entry.category!)}');
      return;
    }
    _close(entry);
  }

  void _move(int index, int slot) {
    setState(() => _index = index);
    final items = _items;
    // A wrap or pointer scroll can leave the selected row completely unbuilt.
    // Seek by the measured range, then center the actual variable-height row.
    var attempts = 0;
    void reveal(Duration _) {
      if (!mounted || items != _items || _previous != null || index != _index || !_scroll.hasClients) return;
      final list = _list.currentContext?.findRenderObject() as RenderSliverList?;
      if (list == null || list.firstChild == null) return;
      final first = list.firstChild!, last = list.lastChild!;
      final start = list.indexOf(first), end = list.indexOf(last);
      final position = _scroll.position;
      if (slot >= start && slot <= end) {
        var child = first;
        for (var i = start; i < slot; i++) {
          child = list.childAfter(child)!;
        }
        position.ensureVisible(child, alignment: .5);
        return;
      }
      final top = list.childScrollOffset(first)!;
      final average = (list.childScrollOffset(last)! + last.size.height - top) / (end - start + 1);
      final target = top + (slot - start) * average;
      final offset = target.clamp(0.0, position.maxScrollExtent);
      if (offset == position.pixels || ++attempts > 8) return;
      _scroll.jumpTo(offset);
      WidgetsBinding.instance.addPostFrameCallback(reveal);
    }

    WidgetsBinding.instance.addPostFrameCallback(reveal);
  }

  // Keep headings and emphasis from leaking Markdown punctuation into rows.
  String _excerpt(String raw) => raw
      .replaceAll(RegExp(r'^\s*#{1,6}\s+', multiLine: true), '')
      .replaceAllMapped(RegExp(r'\*\*([^*\n]+)\*\*'), (m) => m[1]!)
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  Widget _marked(String text, int lines, String term) {
    final match = term.isEmpty || term.runes.length > 256
        ? null
        : RegExp(
            term.split(RegExp(r'\s+')).map(RegExp.escape).join('|'),
            caseSensitive: false,
            unicode: true,
          ).firstMatch(text);
    if (match == null) return Text(text, maxLines: lines, overflow: TextOverflow.ellipsis);
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: text.substring(0, match.start)),
          TextSpan(
            text: match.group(0),
            style: const TextStyle(fontWeight: TRTypography.bold),
          ),
          TextSpan(text: text.substring(match.end)),
        ],
      ),
      maxLines: lines,
      overflow: TextOverflow.ellipsis,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final names = {
      'all': l.statusAll,
      'chat': l.searchChats,
      'note': l.notesTitle,
      'file': l.settingsFiles,
      'project': l.homeProjects,
      'capsule': l.settingsCapsules,
      'skill': l.settingsSkills,
      'schedule': l.schedulesTitle,
      'env': l.settingsEnvironments,
      'mcp': l.settingsMcp,
      'settings': l.settingsTitle,
      'command': l.searchCommands,
      'help': l.commandShortcuts,
    };
    final term = _previous?.term ?? _term;
    final scope = _previous?.scope ?? _scope;
    // Each section contributes a heading and an indexed range. Even after many
    // pages, a key press only rebuilds the visible rows, not all their callbacks.
    final groups = <_SearchGroup>[];
    var count = 0;
    var slots = 0;
    void section<T>(
      String title,
      List<T> items,
      Widget Function(T, int, VoidCallback) build,
      void Function(T) open, {
      String? action,
      VoidCallback? onAction,
    }) {
      if (items.isEmpty) return;
      final first = count;
      groups.add((
        first: first,
        slot: slots,
        heading: TRNavigationSection.heading(
          label: Text(title),
          action: action == null
              ? null
              : TRButton(
                  appearance: AppAction.auxiliary,
                  uiSize: UnumSize.secondary(context),
                  onPressed: onAction,
                  child: Text(action),
                ),
        ),
        build: (i) => build(items[i], first + i, () => open(items[i])),
        open: (i) => open(items[i]),
      ));
      count += items.length;
      slots += 1 + items.length;
    }

    final mainId = session.conversations?.where((c) => c.isMain).firstOrNull?.id;
    TRNavigationRow row(
      String title,
      IconData icon,
      int index,
      VoidCallback open, {
      String? detail,
      Widget? trailing,
    }) => TRNavigationRow(
      leading: Icon(icon),
      label: _marked(title, 1, term),
      description: detail == null || detail.isEmpty ? null : _marked(detail, 2, term),
      selected: index == _index && !widget.mobile,
      disclosure: false,
      trailing: trailing,
      onPressed: open,
    );

    TRNavigationRow command(_Command e, int index, VoidCallback open) => row(
      e.title,
      e.icon,
      index,
      open,
      trailing: e.binding == null || widget.mobile ? null : AppText.hintLabel(e.binding!.label),
    );
    TRNavigationRow hitRow(SearchHit h, int index, VoidCallback open) {
      final project = session.project(h.project)?.name;
      final detail = [
        if (h.snippet.isNotEmpty) _excerpt(h.snippet),
        if (h.detail.isNotEmpty) h.detail,
        ?project,
        if (h.count > 1) l.searchMatches(h.count),
      ].join(' · ');
      final main = h.kind == 'chat' && h.id == mainId;
      return row(
        main ? 'Unum' : h.title,
        main ? LucideIcons.sparkles : _icons[h.kind]!,
        index,
        open,
        detail: detail,
      );
    }

    if (scope == 'all' && term.isEmpty) {
      final history = _store.recentSearches;
      section(
        l.searchRecent,
        history,
        (q, index, open) => row(
          q,
          LucideIcons.history,
          index,
          open,
          trailing: TRIconButton(
            appearance: AppAction.auxiliary,
            icon: const Icon(LucideIcons.x),
            label: l.commonRemove,
            onPressed: () => setState(() => _store.saveSearches(history.where((e) => e != q))),
          ),
        ),
        _setText,
        action: l.searchClear,
        onAction: () => setState(() => _store.saveSearches([])),
      );
      final recent = [...?session.conversations?.where((c) => !c.isMain)]
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      section(
        l.searchRecentChats,
        [
          for (final c in recent.take(4))
            SearchHit(id: c.id, title: c.title, kind: 'chat', project: c.project),
        ],
        hitRow,
        _open,
        action: l.searchAllResults,
        onAction: () => _selectScope('chat'),
      );
      section(
        l.searchQuick,
        widget.args.actions
            .where(
              (e) => [
                l.chatNewConversation,
                l.commandProject,
                l.settingsTitle,
                l.commandShortcuts,
              ].contains(e.title),
            )
            .toList(),
        command,
        _run,
      );
    } else {
      for (final kind in _icons.keys) {
        if (scope != 'all' && kind != scope) continue;
        final more = scope == 'all' && _more.contains(kind);
        section(
          names[kind]!,
          scope == 'all' ? _items.where((h) => h.kind == kind).toList() : _items,
          hitRow,
          _open,
          action: more ? l.searchAllResults : null,
          onAction: () => _selectScope(kind),
        );
      }
      final filter = SettingsCategoryList(session: session, query: term);
      for (final kind in ['command', 'settings', 'help']) {
        if (kind != scope && !(scope == 'all' && kind != 'help')) continue;
        final actions = widget.args.actions.where((e) {
          if (kind == 'help') return e.binding != null && e.title.toLowerCase().contains(term.toLowerCase());
          if (kind == 'settings') return e.category != null && filter.matches(e.category!, l);
          return e.group == _Group.command &&
              e.binding != _paletteKey &&
              e.title.toLowerCase().contains(term.toLowerCase());
        }).toList();
        final more = scope == 'all' && actions.length > 4;
        section(
          names[kind]!,
          more ? actions.take(4).toList() : actions,
          command,
          _run,
          action: more ? l.searchAllResults : null,
          onAction: () => _selectScope(kind),
        );
      }
    }
    final standalone = groups.isEmpty;
    Widget? footer;
    if (_searchPending) {
      // Keep the continuation slot at its normal height while appending.
      if (_previous == null && _more.contains(_scope)) {
        footer = TRButton(
          appearance: AppAction.auxiliary,
          onPressed: null,
          loading: widget.mobile && _showProgress,
          child: Text(l.commonLoadMore),
        );
      } else if (widget.mobile) {
        footer = Center(child: _showProgress ? const TRSpinner() : const SizedBox.shrink());
      }
    } else if (_failed) {
      footer = TRButton(
        appearance: AppAction.auxiliary,
        onPressed: _fetch,
        child: Text('${l.searchFailure} · ${l.routerRetry}'),
      );
    } else if (_more.contains(_scope)) {
      footer = TRButton(appearance: AppAction.auxiliary, onPressed: _next, child: Text(l.commonLoadMore));
    } else if (standalone) {
      footer = AppText.secondary(l.commandNone, align: TRTextAlign.center);
    }
    void submit() {
      if ((_searchPending && (_previous != null || _items.isEmpty)) || _index >= count) return;
      final group = groups.lastWhere((g) => g.first <= _index);
      group.open(_index - group.first);
    }

    final search = Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        final key = event.logicalKey;
        final arrow = key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp;
        if (_query.value.composing.isValid ||
            (event is! KeyDownEvent && !(arrow && event is KeyRepeatEvent))) {
          return KeyEventResult.ignored;
        }
        if ((!widget.mobile && key == LogicalKeyboardKey.escape) || _paletteKey.matches(event)) {
          _close();
        } else if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
          submit();
        } else if (_previous == null && count > 0 && arrow) {
          final index = (_index + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)) % count;
          final group = groups.lastWhere((g) => g.first <= index);
          _move(index, group.slot + 1 + index - group.first);
        } else {
          return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      child: SearchInput(
        key: const ValueKey('unified-search'),
        controller: _query,
        focusNode: _focus,
        showIcon: !widget.mobile,
        loading: !widget.mobile && _showProgress && _searchPending,
        placeholder: l.commandHint,
        onChanged: (_) => setState(() => _refresh()),
        onSubmitted: (_) => submit(),
        onClear: () => _setText('', tab: 'all'),
      ),
    );
    // Keep infrequent scopes reachable without scrolling through a long strip.
    // A selected secondary scope gets its own pill until the user switches.
    final size = UnumSize.searchTabs(context);
    final tabs = LayoutBuilder(
      builder: (context, box) {
        // Keep the active filter and All reachable. Move the remaining filters
        // into the same menu instead of clipping a tab or shrinking its target.
        final primary = ['all', 'chat', 'note', 'file', if (!widget.mobile) 'project'];
        final gap = AppGap.of(context).inline;
        final room = box.maxWidth - TRControlMetrics.heightOf(size) - gap;
        final painter = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        );
        final style = TRControlMetrics.labelStyleOf(size);
        double measure(String name) {
          painter.text = TextSpan(text: names[name]!, style: style);
          painter.layout();
          return painter.width.ceilToDouble() + 2 * TRControlMetrics.inlinePaddingOf(size);
        }

        final widths = {
          for (final name in {...primary, _scope}) name: measure(name),
        };
        painter.dispose();
        final visible = <String>{...primary, _scope};
        while (visible.length > 1 && visible.fold<double>(-gap, (n, key) => n + widths[key]! + gap) > room) {
          final remove = visible.lastWhere((key) => key != _scope);
          visible.remove(remove);
          primary.remove(remove);
        }
        return Row(
          spacing: AppGap.of(context).inline,
          children: [
            Expanded(
              child: TRTabs.pills(
                value: _scope,
                uiSize: size,
                semanticLabel: l.searchFilters,
                onValueChange: _selectScope,
                tabs: [for (final key in visible) TRTabsTab(value: key, label: names[key]!)],
              ),
            ),
            TRMenu.icon(
              icon: const Icon(LucideIcons.ellipsis),
              label: l.searchFilters,
              uiSize: size,
              menuChildren: [
                for (final e in names.entries)
                  if (!primary.contains(e.key))
                    TRMenuRadioItem<String>(
                      groupValue: _scope,
                      value: e.key,
                      onChanged: (_) => _selectScope(e.key),
                      closeOnActivate: true,
                      child: Text(e.value),
                    ),
              ],
            ),
          ],
        );
      },
    );
    final results = CollectionContinuation(
      controller: _scroll,
      next: _failed ? null : _next,
      child: CustomScrollView(
        key: const ValueKey('search-results'),
        controller: _scroll,
        keyboardDismissBehavior: widget.mobile
            ? ScrollViewKeyboardDismissBehavior.onDrag
            : ScrollViewKeyboardDismissBehavior.manual,
        slivers: [
          SliverPadding(
            padding: widget.mobile
                ? EdgeInsets.symmetric(horizontal: AppGap.of(context).group)
                : EdgeInsets.zero,
            sliver: standalone
                ? SliverFillRemaining(hasScrollBody: false, child: Center(child: footer))
                : SliverList.builder(
                    key: _list,
                    itemCount: slots + (footer == null ? 0 : 1),
                    itemBuilder: (_, slot) {
                      if (slot == slots) return footer;
                      final group = groups.lastWhere((g) => g.slot <= slot);
                      if (slot == group.slot) return group.heading;
                      final i = slot - group.slot - 1;
                      return Padding(
                        padding: i == 0 ? EdgeInsets.zero : EdgeInsets.only(top: AppGap.of(context).caption),
                        child: TRNavigationGroup(children: [group.build(i)]),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
    if (widget.mobile) {
      return TRSurface.page(
        child: SafeArea(
          // TRSurface.page already resizes the body above the keyboard.
          child: pagePane(
            header: SearchHeader.standalone(context, controller: _query, field: search, onBack: _close),
            body: Column(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: TRPaneHeader.inlineInsetFor(MediaQuery.sizeOf(context).width),
                  ),
                  child: tabs,
                ),
                Expanded(child: results),
              ],
            ),
          ),
        ),
      );
    }
    final stale = _previous != null;
    return TRDialog(
      size: TRDialogSize.large,
      title: TRFlowColumn.group(crossAxisAlignment: CrossAxisAlignment.center, children: [search, tabs]),
      content: ExcludeFocus(
        excluding: stale,
        child: IgnorePointer(
          ignoring: stale,
          // A fixed TRDialog passes its body height as the minimum inside
          // its scroll area. Leave that area at zero overflow; only the lazy
          // viewport should scroll and own the platform scrollbar.
          child: LayoutBuilder(
            builder: (_, bounds) => SizedBox(height: bounds.minHeight, child: results),
          ),
        ),
      ),
      actions: AppText.hintLabel(l.commandKeys),
    );
  }
}
