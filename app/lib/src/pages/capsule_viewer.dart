part of 'capsules_page.dart';

class CapsulesSettings extends StatefulWidget {
  const CapsulesSettings({
    required this.session,
    this.name,
    this.launch,
    this.leading,
    this.pickSource = _pickCapsuleSource,
    super.key,
  });
  final AppSession session;
  final Future<XFile?> Function() pickSource;
  final String? name;
  final CapsuleLaunch? launch;
  final Widget? leading;

  @override
  State<CapsulesSettings> createState() => _CapsulesSettingsState();
}

class _CapsulesSettingsState extends State<CapsulesSettings>
    with LiveResources, CommandLane, SettingsAsyncAction<CapsulesSettings>, _CapsuleManagement {
  @override
  AppSession get actionSession => widget.session;
  bool browserAvailable = false;
  CapsuleSummary? card;
  CapsuleView? view;
  final search = TextEditingController();
  bool searching = false, viewing = false, failed = false, paused = false;
  bool _menuOpen = false;
  bool get _listView => widget.session.capsuleListView;
  int instance = 0;

  /// Present while a view that may refresh is open.
  CapsuleRefresh? refresher;
  bool _edited = false, _covered = false;

  void _startRefresh(CapsuleSummary item) {
    _stopRefresh();
    _edited = false;
    if (item.refreshRequest == null && !item.canRefresh) return;
    refresher = CapsuleRefresh(
      permitted: item.canRefresh,
      api: widget.session.api,
      id: item.id,
      revision: item.revision,
      reconnected: widget.session.activity.resources.reconnected,
      onSignIn: usesViewer(item) ? (challenge) => _confirmSignIn(item, challenge) : null,
    );
    if (!usesViewer(item)) refresher!.pageStatus.addListener(_refreshed);
    _followRefresh();
  }

  void _stopRefresh() {
    refresher?.dispose();
    refresher = null;
  }

  void _followRefresh() {
    if (_covered || paused || failed) {
      refresher?.detach();
    } else {
      refresher?.attach();
    }
  }

  // The built-in renderer has no page script to read the new data itself.
  // Never replace what the owner is typing.
  Future<void> _refreshed() async {
    final current = refresher;
    if (current?.pageStatus.value?.state != RefreshState.succeeded || view == null || _edited) return;
    try {
      final next = await widget.session.api.runCapsule(card!.id, revision: current!.revision);
      if (mounted && current == refresher && view != null && !_edited && !busy) setState(() => view = next);
    } on Exception {
      // Keep the current view.
    }
  }

  Future<String?> _confirmSignIn(CapsuleSummary item, RefreshStatus challenge) async {
    final current = refresher;
    final request = item.refreshRequest;
    final route = ModalRoute.of(context);
    bool active() =>
        mounted &&
        !failed &&
        !busy &&
        !_covered &&
        !_menuOpen &&
        route?.isCurrent == true &&
        item == card &&
        current == refresher &&
        current?.api == widget.session.api &&
        current?.status == challenge;
    if (!active() ||
        paused ||
        request == null ||
        !request.available ||
        request.profile == null ||
        challenge.run == null ||
        request.origins.isEmpty) {
      return 'unavailable';
    }
    final addresses = _loginAddresses(request.origins, challenge.loginUrl);
    if (addresses.isEmpty) return 'unavailable';
    final l = context.l10n;
    final queries = widget.session.queries;
    // Native surfaces paint above dialogs. Remove the untrusted view first.
    setState(() => paused = true);
    _followRefresh();
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!active() || !mounted) return 'stale';
      final confirmed = await confirmSettingsDanger(
        context,
        title: l.capsuleRefreshLogin,
        description:
            '${l.capsuleRefreshProfile}: ${request.profileName}\n${l.capsuleRefreshSites}: ${request.origins.join(', ')}',
        action: l.capsuleSignInAgain,
      );
      // A modal can complete before the underlying route is current again.
      await WidgetsBinding.instance.endOfFrame;
      if (!confirmed) return 'cancelled';
      if (!active()) return 'stale';
      final fresh = await queries.fresh(queries.capsule(item.id));
      if (!active() ||
          fresh == null ||
          fresh.revision != item.revision ||
          !fresh.canRunBrowser ||
          !fresh.canRefresh ||
          fresh.refreshRequest?.profileName != request.profileName ||
          fresh.refreshRequest?.fingerprint != request.fingerprint) {
        return 'stale';
      }
      final latest = await queries.api.capsuleRefreshStatus(item.id, item.revision);
      if (!active() ||
          latest.state != RefreshState.loginRequired ||
          latest.run != challenge.run ||
          latest.loginUrl != challenge.loginUrl ||
          latest.finishedAt != challenge.finishedAt) {
        return 'stale';
      }
      final shown = await _signIn(item, request.profile!, addresses);
      await WidgetsBinding.instance.endOfFrame;
      if (!active()) return 'stale';
      return shown ? null : 'cancelled';
    } finally {
      if (active()) {
        setState(() {
          paused = false;
          instance++;
        });
        _followRefresh();
      }
    }
  }

  Future<bool> _signIn(CapsuleSummary item, String profile, List<String> addresses) async {
    final closed = Completer<bool>();
    final api = widget.session.api;
    await showTRViewer<void>(
      context: context,
      builder: (_) => BrowserViewer.signIn(
        profile: profile,
        addresses: addresses,
        api: api,
        connect: () => api.capsuleBrowserSocket(profile, item.id, item.revision),
        onClosed: (shown) {
          if (!closed.isCompleted) closed.complete(shown);
        },
      ),
    );
    // The server saves the session while closing. Never force a refresh here.
    return closed.future;
  }

  Future<void> _entered(Animation<double>? animation) async {
    if (animation == null || !animation.isAnimating) return;
    final done = Completer<void>();
    void settled(AnimationStatus status) {
      if (!status.isAnimating && !done.isCompleted) done.complete();
    }

    animation.addStatusListener(settled);
    await done.future;
    animation.removeStatusListener(settled);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _covered = !TickerMode.valuesOf(context).enabled;
    // The shell retains the library navigator while other surfaces cover it.
    // Dispose its embedded view, including native overlays, without auto-resuming.
    if (!TickerMode.valuesOf(context).enabled && viewing && card?.hasBrowser == true) paused = true;
    _followRefresh();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _stopRefresh();
    search.dispose();
    super.dispose();
  }

  List<CapsuleSummary>? capsuleCards;
  String? _cursor;
  String _term = '';
  int _request = 0;
  bool _reading = false;
  Timer? _debounce;

  bool get more => _cursor != null && error == null && !_reading && !busy;

  void loadMore() {
    if (mounted && more) unawaited(_readPage(append: true));
  }

  void searchChanged(String value) {
    final term = value.trim();
    if (term == _term) return;
    _debounce?.cancel();
    setState(() {
      _request++;
      _term = term;
      _cursor = null;
      _reading = false;
      capsuleCards = null;
      error = null;
    });
    _debounce = Timer(term.isEmpty ? Duration.zero : const Duration(milliseconds: 250), reload);
  }

  void clearFilters() {
    search.clear();
    searchChanged('');
  }

  @override
  void initState() {
    super.initState();
    final queries = widget.session.queries;
    if (widget.name case final name?) {
      // Only restore the editor from cache. Never execute a cached view or grant.
      final cached = queries.peek(queries.capsule(name));
      if (cached != null && !cached.hasView) card = cached;
    } else {
      final cached = queries.peek(Queries.capsuleLibrary);
      capsuleCards = cached?.items;
      _cursor = cached?.nextCursor;
    }
    final launch = widget.launch;
    if (launch != null && !launch.consumed && launch.id == widget.name) {
      launch.consumed = true;
      unawaited(
        reload().then((_) async {
          if (!mounted ||
              error != null ||
              card?.hasView != true ||
              (launch.revision != null && card?.revision != launch.revision) ||
              ModalRoute.of(context)?.isCurrent != true) {
            return;
          }
          // A prompt opened mid-transition freezes both pages behind it.
          await _entered(ModalRoute.of(context)?.animation);
          if (!mounted || card == null || ModalRoute.of(context)?.isCurrent != true) return;
          await openCapsule(card!);
        }),
      );
    } else {
      reload();
    }
    if (widget.name == null) {
      watchResources(widget.session, {'capsules'}, () async {
        if (busy || _reading || (_debounce?.isActive ?? false)) throw const RetryResource();
        await _readPage(live: true);
      });
    }
  }

  @override
  Future<void> refreshLibrary() async {
    // The detail history caller reloads the selected revision after the dialog.
    if (widget.name == null) await _readPage(management: true);
  }

  Future<void> _readPage({bool append = false, bool live = false, bool management = false}) async {
    final request = ++_request;
    final session = widget.session;
    final term = _term;
    final target = append ? 0 : capsuleCards?.length ?? 0;
    var cursor = append ? _cursor : null;
    final rows = <String, CapsuleSummary>{
      if (append)
        for (final item in capsuleCards!) item.id: item,
    };
    setState(() {
      _reading = true;
      if (!management && !live) error = null;
    });
    try {
      // Refresh only the loaded prefix so deep scroll positions survive a mutation.
      do {
        final page = term.isEmpty && cursor == null
            ? await session.queries.fresh(Queries.capsuleLibrary)
            : await session.queries.readCapsules(term, cursor);
        if (!mounted || request != _request) return;
        if (live && busy) throw const RetryResource();
        for (final item in page.items) {
          rows[item.id] = item;
        }
        if (page.nextCursor != null && (page.items.isEmpty || page.nextCursor == cursor)) {
          throw const FormatException('Invalid capsule cursor');
        }
        cursor = page.nextCursor;
      } while (cursor != null && rows.length < target);
      capsuleCards = rows.values.toList();
      _cursor = cursor;
      if (!management) error = null;
    } on Exception catch (e) {
      if (!mounted || request != _request) return;
      if (live || management) rethrow;
      if (e is ApiException && e.unauthorized) {
        await session.unauthorized();
      } else {
        error = e is ApiException ? e.message : e.toString();
      }
    } finally {
      if (mounted && request == _request) setState(() => _reading = false);
    }
  }

  // A retry always resolves the current revision and starts a new read.
  Future<void> reload() {
    if (widget.name == null) return _readPage();
    return run(_readDetail);
  }

  @override
  Future<void> accessSaved() async {
    if (widget.name == null) return;
    // Do not resume an old DOM, form or refresh stream under new bindings.
    setState(() {
      paused = failed = false;
      instance++;
    });
    await _readDetail();
  }

  Future<void> _readDetail() async {
    _stopRefresh();
    view = null;
    viewing = false;
    final queries = widget.session.queries;
    final current = await queries.fresh(queries.capsule(widget.name!));
    if (!mounted) return;
    card = current;
    if (card == null) {
      error = context.l10n.capsuleUnavailable;
      return;
    }
    if (!card!.hasView) return;
    if (!card!.runAllowed) {
      error = context.l10n.capsuleRunBlocked;
      return;
    }
    browserAvailable = card!.hasBrowser && await capsuleBrowserAvailable();
  }

  Future<void> _policy() async {
    if (busy) return;
    await openPermissions(context, widget.session, PermissionScope.capsules);
    if (mounted) await reload();
  }

  Future<void> _manage(CapsuleSummary item, Future<void> Function(CapsuleSummary) action) async {
    await action(item);
    if (mounted && error == null) await reload();
  }

  bool usesViewer(CapsuleSummary item) => browserAvailable && item.hasBrowser;

  Future<void> openCapsule(CapsuleSummary current) async {
    if (busy || current != card || !TickerMode.valuesOf(context).enabled) return;
    final browser = usesViewer(current);
    if (!current.runAllowed) return;
    if (browser && !current.browser) {
      final l = context.l10n;
      final ok = await confirmSettingsDanger(
        context,
        title: l.capsuleOpen,
        description: l.capsuleBrowserWarning,
        action: l.capsuleBrowserGrant,
      );
      if (!ok || !mounted || busy || current != card) return;
      final granted = await _grant(current);
      if (granted == null) return;
      current = granted;
    }
    if (!browser) {
      viewing = widget.launch != null;
      await run(() => loadView());
      if (!mounted || view == null || error != null || current != card) return;
      setState(() => _startRefresh(current));
      refresher?.opened();
      return;
    }
    setState(() {
      viewing = true;
      failed = false;
      paused = false;
      instance++;
      _startRefresh(current);
    });
  }

  /// One write for one decision, then the exact version it produced.
  Future<CapsuleSummary?> _grant(CapsuleSummary current) async {
    CapsuleSummary? granted;
    await run(() async {
      await widget.session.api.setCapsulePermissions(current, browser: true);
      final queries = widget.session.queries;
      final updated = await queries.fresh(queries.capsule(current.id));
      if (!mounted) return;
      if (updated == null || updated.revision != current.revision + 1 || !updated.canRunBrowser) {
        error = context.l10n.capsuleChanged;
        return;
      }
      granted = card = updated;
    });
    if (!mounted || error != null || ModalRoute.of(context)?.isCurrent != true) return null;
    return granted;
  }

  Widget running(CapsuleSummary item) {
    final l = context.l10n;
    final browser = usesViewer(item);
    void close() {
      if (widget.launch == null) {
        reload();
      } else {
        Navigator.of(context).maybePop();
      }
    }

    return TRSurface.page(
      child: SafeArea(
        child: Column(
          children: [
            TRPaneHeader.standard(
              leading: TRPaneLeading.icon(icon: LucideIcons.arrowLeft, label: l.commonBack, onPressed: close),
              title: TRPaneTitle.text(item.title),
              trailing: TRPaneTrailing.icons(
                options(
                  item,
                  onOpen: browser ? () => setState(() => _menuOpen = true) : null,
                  onClose: browser ? () => setState(() => _menuOpen = false) : null,
                ),
              ),
            ),
            Expanded(
              child: browser
                  ? failed || paused
                        ? Center(
                            child: TRFlowColumn.group(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                if (failed) TRText(l.capsuleBrowserStopped),
                                TRButton(onPressed: () => openCapsule(item), child: Text(l.capsuleOpen)),
                              ],
                            ),
                          )
                        : CapsuleBrowser(
                            key: ValueKey(instance),
                            // A menu action can keep a dialog above the view after the menu closes.
                            covered: _menuOpen || busy,
                            queries: widget.session.queries,
                            card: item,
                            refresh: refresher,
                            onLoaded: () => refresher?.opened(),
                            onFailure: () {
                              if (!mounted) return;
                              setState(() => failed = true);
                              _followRefresh();
                            },
                          )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(TRLayoutGap.pageInset),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: TRMeasurements.readingWidth),
                          child: view == null ? const LoadingRows() : document(view!),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> loadView([Map<String, String> fields = const {}]) async {
    final previous = view;
    view = null;
    try {
      view = await widget.session.api.runCapsule(
        card!.id,
        revision: previous?.revision ?? card!.revision,
        fields: fields,
      );
    } on ApiException catch (e) {
      if (e.status != 409) rethrow;
      if (mounted) error = context.l10n.capsuleChanged;
    }
  }

  Widget document(CapsuleView current) => _CapsuleDocument(
    key: ObjectKey(current),
    html: current.html,
    edited: () => _edited = true,
    submit: (fields) {
      if (view == current) run(() => loadView(fields));
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final list = widget.name == null;
    if (card case final item? when !busy && browserAvailable && item.refreshRequest != null) {
      for (final id in demoRefreshScenes) {
        widget.session.onScenario(context, id, () => openCapsule(item));
      }
    }
    if (card case final item? when viewing && item.hasView && error == null) return running(item);
    if (card case final item? when !list && !item.hasView && error == null) {
      return _ToolCapsuleDetails(
        session: widget.session,
        name: item.id,
        title: item.title,
        leading: widget.leading,
        editAction: busy ? null : () => _manage(item, editInfo),
        policyAction: busy ? null : _policy,
        accountsAction: busy ? null : () => editAccess(item, accountsOnly: true),
        permissionsAction: busy ? null : () => editAccess(item),
        historyAction: item.hasHistory
            ? () async {
                await history(item);
                if (mounted) reload();
              }
            : null,
      );
    }
    final term = search.text.trim();
    final matches = capsuleCards;
    final create = CollectionCreate(
      l.capsuleCreate,
      busy ? null : () => createCapsule(context, widget.session),
    );
    final upload = TRPaneAction(
      label: l.capsuleImport,
      icon: LucideIcons.upload,
      iconOnly: true,
      onPressed: busy || widget.session.isDemo ? null : importSource,
    );
    void launch(CapsuleSummary item) {
      context.go(Routes.capsule(item.id), extra: CapsuleLaunch(item.id, item.revision));
    }

    final layout = TRPaneAction(
      label: _listView ? l.filesGridView : l.filesListView,
      icon: _listView ? LucideIcons.layoutGrid : LucideIcons.list,
      iconOnly: true,
      onPressed: () => setState(() {
        unawaited(widget.session.setCapsuleListView(!_listView));
      }),
    );
    Widget grid([List<CapsuleSummary>? items]) => _CapsuleGrid(
      key: ValueKey((term, _listView)),
      listView: _listView,
      items: items,
      options: options,
      open: busy ? null : launch,
    );
    final showing = list && matches != null && matches.isNotEmpty;
    return SettingsPage(
      collection: showing ? grid(matches) : null,
      next: showing && more ? loadMore : null,
      tools: list
          ? BrowseTools(
              controller: search,
              placeholder: l.capsuleSearch,
              changed: searchChanged,
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: TRMenu.icon(
                label: l.chatView,
                icon: const Icon(LucideIcons.ellipsis),
                menuChildren: [
                  for (final action in [layout, upload])
                    TRMenuItem(
                      leadingIcon: Icon(action.icon),
                      onPressed: action.onPressed,
                      child: Text(action.label),
                    ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.shield),
                    onPressed: busy ? null : _policy,
                    child: Text(l.capsulePermissionTitle),
                  ),
                ],
              ),
            )
          : null,
      pattern: list ? Collection(create: create, secondary: [upload, layout]) : const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        list ? l.settingsCapsules : card?.title ?? l.settingsCapsules,
        readingColumn: !list && view == null,
      ),
      error: error,
      retry: list ? reload : null,
      children: [
        if (card case final item?
            when item.hasView && view == null && (error == null || !item.runAllowed)) ...[
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                leading: capsuleMark(context, item.icon, item.color, item.id),
                label: Text(l.capsuleEditInfo),
                description: Text(
                  [
                    if (item.description.isNotEmpty) item.description,
                    '${l.capsuleVersion} ${item.revision}',
                  ].join(' · '),
                ),
                onPressed: busy ? null : () => _manage(item, editInfo),
              ),
              if (item.runAllowed)
                TRNavigationRow(
                  leading: const Icon(LucideIcons.externalLink),
                  label: Text(l.capsuleOpen),
                  disclosure: false,
                  onPressed: busy ? null : () => openCapsule(item),
                ),
            ],
          ),
          Section.list(
            title: l.capsuleConnections,
            children: _accessRows(
              l,
              busy: busy,
              policy: _policy,
              permissions: () => editAccess(item),
              accounts: () => editAccess(item, accountsOnly: true),
            ),
          ),
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(l.capsuleHistory),
                leading: const Icon(LucideIcons.history),
                onPressed: busy ? null : () => _manage(item, history),
              ),
              TRNavigationRow(
                label: Text(l.capsuleSourceCode),
                leading: const Icon(LucideIcons.code),
                onPressed: busy ? null : () => history(item, currentOnly: true),
              ),
              TRNavigationRow(
                label: Text(l.capsuleDuplicate),
                leading: const Icon(LucideIcons.copyPlus),
                onPressed: busy ? null : () => duplicateCapsule(item),
              ),
              TRNavigationRow(
                label: Text(l.capsuleExport),
                leading: const Icon(LucideIcons.download),
                disclosure: false,
                onPressed: busy || widget.session.isDemo ? null : () => exportSource(item),
              ),
            ],
          ),
          TRSettingsGroup(
            children: [
              settingsDangerRow(
                label: l.commonDelete,
                busy: busy,
                dirty: false,
                onPressed: () => deleteCapsule(item),
              ),
            ],
          ),
        ],
        if (showing) ...[
          if (_cursor != null && error == null)
            TRButton(loading: _reading, onPressed: more ? loadMore : null, child: Text(l.commonLoadMore)),
        ] else if (list)
          ...settingsCollection(
            items: matches,
            error: error,
            skeleton: grid(),
            empty: term.isEmpty
                ? create.empty(title: l.capsulesEmpty, description: l.capsulesCreateHint)
                : SettingsEmptyState.clearFilters(
                    l.capsuleNoResults,
                    description: l.filesClear,
                    clear: clearFilters,
                  ),
            content: (_) => const [],
          )
        else if (error != null && card?.runAllowed != false)
          TRButton(onPressed: reload, child: Text(l.capsuleReload))
        else if (view case final current?) ...[
          document(current),
        ] else if (card == null || busy)
          const LoadingRows(),
      ],
    );
  }
}

// An inert fragment, not a browser. Only explicitly supported elements are
// traversed. No style, event, resource, URL or form destination is interpreted.
class _CapsuleDocument extends StatelessWidget {
  const _CapsuleDocument({required this.html, required this.submit, required this.edited, super.key});
  final VoidCallback edited;
  final String html;
  final ValueChanged<Map<String, String>> submit;

  @override
  Widget build(BuildContext context) => TRFlowColumn.sections(
    mainAxisSize: MainAxisSize.max,
    children: [
      for (final node in parseFragment(html).children)
        if (node.localName == 'form') _CapsuleForm(node, submit, edited) else ..._blocks(context, node),
    ],
  );
}

List<InlineSpan> _inline(dom.Element element, [int depth = 0]) => [
  for (final node in element.nodes)
    if (node is dom.Text)
      TextSpan(text: node.data.replaceAll(RegExp(r'\s+'), ' '))
    else if (node is dom.Element && node.localName == 'strong' && depth < 16)
      TextSpan(
        style: const TextStyle(fontWeight: TRTypography.bold),
        children: _inline(node, depth + 1),
      ),
];

Iterable<Widget> _blocks(BuildContext context, dom.Element node) sync* {
  final tag = node.localName;
  if (tag == 'ul') {
    for (final item in node.children.where((e) => e.localName == 'li')) {
      yield* _blocks(context, item);
    }
  } else if (const {'h1', 'h2', 'p', 'li', 'strong'}.contains(tag)) {
    final role = AppText.htmlRole(tag);
    yield Text.rich(
      TextSpan(
        text: tag == 'li' ? '• ' : null,
        style: tag == 'strong' ? const TextStyle(fontWeight: TRTypography.bold) : null,
        children: _inline(node),
      ),
      style: TRTypography.resolve(context, role),
    );
  }
}

class _CapsuleForm extends StatefulWidget {
  const _CapsuleForm(this.form, this.submit, this.edited);
  final VoidCallback edited;
  final dom.Element form;
  final ValueChanged<Map<String, String>> submit;
  @override
  State<_CapsuleForm> createState() => _CapsuleFormState();
}

class _CapsuleFormState extends State<_CapsuleForm> {
  final fields = <String, String>{};

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (final node in widget.form.children) {
      final name = node.attributes['name'];
      final value = node.attributes['value'] ?? '';
      switch (node.localName) {
        case 'input' when name != null && name.isNotEmpty:
          final type = node.attributes['type']?.toLowerCase() ?? 'text';
          if (type != 'text' && type != 'hidden') continue;
          fields.putIfAbsent(name, () => value);
          if (type == 'text') {
            children.add(
              TRTextField(
                label: name,
                initialValue: value,
                onChanged: (v) {
                  fields[name] = v;
                  widget.edited();
                },
              ),
            );
          }
        case 'button' when name != null && name.isNotEmpty:
          final label = TextSpan(children: _inline(node)).toPlainText().trim();
          children.add(
            TRButton(
              onPressed: () => widget.submit({...fields, name: value}),
              child: Text(label.isEmpty ? name : label),
            ),
          );
        default:
          children.addAll(_blocks(context, node));
      }
    }
    return TRFlowColumn.group(mainAxisSize: MainAxisSize.max, children: children);
  }
}
