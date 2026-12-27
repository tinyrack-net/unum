part of 'capsules_page.dart';

enum _Permission { internet, personalData, refresh }

class CapsulesSettings extends StatefulWidget {
  const CapsulesSettings({
    required this.session,
    this.name,
    this.launch,
    this.leading,
    this.pickSource = _pickPodSource,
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
    with LiveResources, CommandLane, SettingsAsyncAction<CapsulesSettings>, _PodManagement {
  @override
  AppSession get actionSession => widget.session;
  bool browserAvailable = false;
  PodSummary? pod;
  PodView? view;
  final search = TextEditingController();
  bool searching = false, viewing = false, failed = false, paused = false;
  int instance = 0;

  /// Present while a view that may refresh is open.
  CapsuleRefresh? refresher;
  bool _edited = false, _covered = false;

  void _startRefresh(PodSummary item) {
    _stopRefresh();
    _edited = false;
    if (!item.canRefresh) return;
    refresher = CapsuleRefresh(
      api: widget.session.api,
      id: item.id,
      revision: item.revision,
      reconnected: widget.session.activity.resources.reconnected,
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
      final next = await widget.session.api.runPod(pod!.id, revision: current!.revision);
      if (mounted && current == refresher && view != null && !_edited && !busy) setState(() => view = next);
    } on Exception {
      // The saved view and its time remain.
    }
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

  Future<void> _signIn(PodSummary item) async {
    final request = item.refreshRequest!;
    final current = refresher;
    final profile = request.profile;
    if (current == null || profile == null || paused) return;
    final addresses = [?current.status?.loginUrl, ?request.origins.firstOrNull].where((url) {
      final uri = Uri.tryParse(url);
      return uri != null && uri.isScheme('https') && uri.host.isNotEmpty && uri.userInfo.isEmpty;
    }).toSet();
    final closed = Completer<bool>();
    final api = widget.session.api;
    // Native views paint above dialogs. Close this one before opening another.
    setState(() => paused = usesViewer(item));
    _followRefresh();
    await showTRViewer<void>(
      context: context,
      builder: (_) => BrowserViewer.signIn(
        profile: profile,
        addresses: addresses.toList(),
        api: api,
        connect: () => api.capsuleBrowserSocket(profile, item.id, item.revision),
        onClosed: (shown) {
          if (!closed.isCompleted) closed.complete(shown);
        },
      ),
    );
    if (!mounted || current != refresher) return;
    setState(() {
      paused = false;
      instance++;
    });
    _followRefresh();
    // The session saves the sign-in while closing.
    final shown = await closed.future;
    if (shown && mounted && current == refresher) await current.force();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _covered = !TickerMode.valuesOf(context).enabled;
    // The shell retains the library navigator while other surfaces cover it.
    // Dispose its embedded view, including native overlays, without auto-resuming.
    if (!TickerMode.valuesOf(context).enabled && viewing && pod?.hasBrowser == true) paused = true;
    _followRefresh();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _stopRefresh();
    search.dispose();
    super.dispose();
  }

  List<PodSummary>? pods;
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
      pods = null;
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
      if (cached != null && !cached.hasView) pod = cached;
    } else {
      final cached = queries.peek(Queries.capsuleLibrary);
      pods = cached?.items;
      _cursor = cached?.nextCursor;
    }
    final launch = widget.launch;
    if (launch != null && !launch.consumed && launch.id == widget.name) {
      launch.consumed = true;
      unawaited(
        reload().then((_) async {
          if (!mounted ||
              error != null ||
              pod?.hasView != true ||
              (launch.revision != null && pod?.revision != launch.revision) ||
              ModalRoute.of(context)?.isCurrent != true) {
            return;
          }
          // A prompt opened mid-transition freezes both pages behind it.
          await _entered(ModalRoute.of(context)?.animation);
          if (!mounted || pod == null || ModalRoute.of(context)?.isCurrent != true) return;
          await openCapsule(pod!);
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
    final target = append ? 0 : pods?.length ?? 0;
    var cursor = append ? _cursor : null;
    final rows = <String, PodSummary>{
      if (append)
        for (final item in pods!) item.id: item,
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
      pods = rows.values.toList();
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

  Future<void> _readDetail() async {
    _stopRefresh();
    view = null;
    viewing = false;
    final queries = widget.session.queries;
    final current = await queries.fresh(queries.capsule(widget.name!));
    if (!mounted) return;
    pod = current;
    if (pod == null) {
      error = context.l10n.capsuleUnavailable;
      return;
    }
    if (!pod!.hasView) return;
    browserAvailable = pod!.hasBrowser && await podBrowserAvailable();
  }

  bool usesViewer(PodSummary item) => browserAvailable && item.hasBrowser;

  Future<void> toggle(PodSummary current, _Permission permission, bool enabled) async {
    if (enabled) {
      final l = context.l10n;
      final (title, warning) = switch (permission) {
        _Permission.internet => (l.capsuleInternet, l.capsuleInternetWarning),
        _Permission.personalData => (l.capsulePersonalData, l.capsulePersonalDataWarning),
        _Permission.refresh => ('', ''),
      };
      final confirmed = permission == _Permission.refresh
          ? await _askRefresh(context, current.refreshRequest!, opening: false) == _Consent.allow
          : await confirmSettingsDanger(context, title: title, description: warning, action: l.capsuleGrant);
      if (!confirmed) return;
    }
    if (!mounted || busy || pod != current) return;
    await run(() async {
      _stopRefresh();
      view = null;
      try {
        await widget.session.api.setPodPermissions(
          current,
          refresh: permission == _Permission.refresh ? enabled : null,
          internet: permission == _Permission.internet ? enabled : current.internet,
          personalData: permission == _Permission.personalData ? enabled : current.personalData,
        );
        widget.session.queries.changed('capsules');
        pod = null;
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        if (mounted) error = context.l10n.capsuleChanged;
      }
    });
    if (mounted && error == null) reload();
  }

  Future<void> openCapsule(PodSummary current) async {
    if (busy || current != pod || !TickerMode.valuesOf(context).enabled) return;
    final browser = usesViewer(current);
    // Older installations and unconfirmed copies need one owner decision.
    final execute = browser && !current.browser;
    var refresh = false;
    final offered = current.refreshRequest?.available == true && !current.refresh;
    if (offered && !await _Declined.contains(widget.session, current)) {
      if (!mounted || busy || current != pod) return;
      final answer = await _askRefresh(context, current.refreshRequest!, browser: execute);
      if (answer == null || !mounted || busy || current != pod) return;
      refresh = answer == _Consent.allow;
      if (!refresh) await _Declined.add(widget.session, current);
    } else if (execute) {
      if (!mounted) return;
      final l = context.l10n;
      final ok = await confirmSettingsDanger(
        context,
        title: l.capsuleOpen,
        description: l.capsuleBrowserWarning,
        action: l.capsuleBrowserGrant,
      );
      if (!ok) return;
    }
    if (!mounted || busy || current != pod) return;
    if (execute || refresh) {
      final granted = await _grant(current, browser: execute, refresh: refresh);
      if (granted == null) return;
      current = granted;
    }
    if (!browser) {
      viewing = widget.launch != null;
      await run(() => loadView());
      if (!mounted || view == null || error != null || current != pod) return;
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
  Future<PodSummary?> _grant(PodSummary current, {required bool browser, required bool refresh}) async {
    PodSummary? granted;
    await run(() async {
      await widget.session.api.setPodPermissions(
        current,
        browser: browser ? true : null,
        refresh: refresh ? true : null,
        internet: current.internet,
        personalData: current.personalData,
      );
      final queries = widget.session.queries;
      final updated = await queries.fresh(queries.capsule(current.id));
      if (!mounted) return;
      if (updated == null ||
          updated.revision != current.revision + 1 ||
          (browser && !updated.canRunBrowser) ||
          (refresh && !updated.canRefresh)) {
        error = context.l10n.capsuleChanged;
        return;
      }
      granted = pod = updated;
    });
    if (!mounted || error != null || ModalRoute.of(context)?.isCurrent != true) return null;
    return granted;
  }

  Widget? _notice(PodSummary item) => switch (refresher) {
    final refresh? => _RefreshNotice(
      refresh,
      signIn: item.refreshRequest?.profile == null ? null : () => _signIn(item),
      reload: reload,
    ),
    null => null,
  };

  Widget _refreshButton(PodSummary item) {
    final refresh = refresher;
    Widget button({bool loading = false, VoidCallback? press}) => TRIconButton(
      appearance: AppAction.auxiliary,
      icon: const Icon(LucideIcons.refreshCw),
      label: context.l10n.capsuleRefresh,
      loading: loading,
      onPressed: busy ? null : press,
    );
    if (refresh == null || failed || paused) return button(press: () => openCapsule(item));
    return ListenableBuilder(
      listenable: refresh,
      builder: (_, _) => button(
        loading: refresh.busy,
        press: refresh.changed
            ? null
            : () {
                _edited = false;
                refresh.force();
              },
      ),
    );
  }

  Widget running(PodSummary item) {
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
                _refreshButton(item),
                options(
                  item,
                  onOpen: () {
                    if (browser) {
                      setState(() {
                        paused = true;
                      });
                      _followRefresh();
                    }
                  },
                ),
              ),
            ),
            if (!failed && !paused) ?_notice(item),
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
                        : PodBrowser(
                            key: ValueKey(instance),
                            queries: widget.session.queries,
                            pod: item,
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
      view = await widget.session.api.runPod(
        pod!.id,
        revision: previous?.revision ?? pod!.revision,
        generation: previous?.generation,
        fields: fields,
      );
    } on ApiException catch (e) {
      if (e.status != 409) rethrow;
      if (mounted) error = context.l10n.capsuleChanged;
    }
  }

  Widget document(PodView current) => _PodDocument(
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
    if (pod case final item? when !busy && browserAvailable && item.refreshRequest != null) {
      for (final id in demoRefreshScenes) {
        widget.session.onScenario(context, id, () => openCapsule(item));
      }
    }
    if (pod case final item? when viewing && item.hasView && error == null) return running(item);
    if (pod case final item? when !list && !item.hasView && error == null) {
      return _ToolCapsuleDetails(
        session: widget.session,
        name: item.id,
        title: item.title,
        leading: widget.leading,
        historyAction: item.hasHistory
            ? () async {
                await history(item);
                if (mounted) reload();
              }
            : null,
      );
    }
    final term = search.text.trim();
    final matches = pods;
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
    void launch(PodSummary item) {
      context.go(Routes.capsule(item.id), extra: CapsuleLaunch(item.id, item.revision));
    }

    Widget grid([List<PodSummary>? items]) =>
        _CapsuleGrid(key: ValueKey(term), items: items, options: options, open: busy ? null : launch);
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
              filter: TRIconButton(
                appearance: AppAction.auxiliary,
                icon: Icon(upload.icon),
                label: upload.label,
                onPressed: upload.onPressed,
              ),
            )
          : null,
      pattern: list ? Collection(create: create, secondary: [upload]) : const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(list ? l.settingsCapsules : pod?.title ?? l.settingsCapsules),
      error: error,
      retry: list ? reload : null,
      children: [
        if (pod case final item? when item.hasView && error == null && view == null)
          TRButton(onPressed: busy ? null : () => openCapsule(item), child: Text(l.capsuleOpen)),
        if (pod case final item? when item.hasView)
          for (final (row, hint) in [
            (
              TRNavigationRow.toggle(
                leading: const Icon(LucideIcons.globe),
                label: Text(l.capsuleInternet),
                checked: item.internet,
                onChanged: busy ? null : (v) => toggle(item, _Permission.internet, v),
              ),
              l.capsuleInternetHint,
            ),
            (
              TRNavigationRow.toggle(
                leading: const Icon(LucideIcons.database),
                label: Text(l.capsulePersonalData),
                checked: item.personalData,
                onChanged: busy ? null : (v) => toggle(item, _Permission.personalData, v),
              ),
              l.capsulePersonalDataHint,
            ),
            if (item.refreshRequest case final request?)
              (
                TRNavigationRow.toggle(
                  leading: const Icon(LucideIcons.refreshCw),
                  label: Text(l.capsuleRefreshAuto),
                  checked: item.refresh,
                  onChanged: busy || !request.available ? null : (v) => toggle(item, _Permission.refresh, v),
                ),
                request.available ? l.capsuleRefreshHint : l.capsuleRefreshNoProfile,
              ),
          ])
            TRFlowColumn.group(
              children: [
                TRSettingsGroup(children: [row]),
                AppText.support(hint),
              ],
            ),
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
        else if (error != null)
          TRButton(onPressed: reload, child: Text(l.capsuleReload))
        else if (view case final current?) ...[
          if (pod case final item?) ?_notice(item),
          document(current),
        ] else if (pod == null || busy)
          const LoadingRows(),
      ],
    );
  }
}

// An inert fragment, not a browser. Only explicitly supported elements are
// traversed. No style, event, resource, URL or form destination is interpreted.
class _PodDocument extends StatelessWidget {
  const _PodDocument({required this.html, required this.submit, required this.edited, super.key});
  final VoidCallback edited;
  final String html;
  final ValueChanged<Map<String, String>> submit;

  @override
  Widget build(BuildContext context) => TRFlowColumn.sections(
    mainAxisSize: MainAxisSize.max,
    children: [
      for (final node in parseFragment(html).children)
        if (node.localName == 'form') _PodForm(node, submit, edited) else ..._blocks(context, node),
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

class _PodForm extends StatefulWidget {
  const _PodForm(this.form, this.submit, this.edited);
  final VoidCallback edited;
  final dom.Element form;
  final ValueChanged<Map<String, String>> submit;
  @override
  State<_PodForm> createState() => _PodFormState();
}

class _PodFormState extends State<_PodForm> {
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
