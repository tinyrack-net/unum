part of 'capsules_page.dart';

enum _Permission { internet, personalData }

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
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The shell retains the library navigator while other surfaces cover it.
    // Dispose its embedded view, including native overlays, without auto-resuming.
    if (!TickerMode.valuesOf(context).enabled && viewing && pod?.hasBrowser == true) paused = true;
  }

  @override
  void dispose() {
    _debounce?.cancel();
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
      };
      final confirmed = await confirmSettingsDanger(
        context,
        title: title,
        description: warning,
        action: l.capsuleGrant,
      );
      if (!confirmed) return;
    }
    if (!mounted || busy || pod != current) return;
    await run(() async {
      view = null;
      try {
        await widget.session.api.setPodPermissions(
          current,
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
    if (!usesViewer(current)) {
      viewing = widget.launch != null;
      await run(() => loadView());
      return;
    }
    // Older installations and unconfirmed copies need one owner decision.
    if (!current.browser) {
      final l = context.l10n;
      final ok = await confirmSettingsDanger(
        context,
        title: l.capsuleOpen,
        description: l.capsuleBrowserWarning,
        action: l.capsuleBrowserGrant,
      );
      if (!ok || !mounted || busy || current != pod) return;
      await run(() async {
        await widget.session.api.setPodPermissions(
          current,
          browser: true,
          internet: current.internet,
          personalData: current.personalData,
        );
        final queries = widget.session.queries;
        final updated = await queries.fresh(queries.capsule(current.id));
        if (!mounted) return;
        if (updated == null || updated.revision != current.revision + 1 || !updated.canRunBrowser) {
          error = context.l10n.capsuleChanged;
          return;
        }
        pod = updated;
      });
      if (!mounted ||
          error != null ||
          pod == null ||
          !pod!.canRunBrowser ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      current = pod!;
    }
    setState(() {
      viewing = true;
      failed = false;
      paused = false;
      instance++;
    });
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
                TRIconButton(
                  appearance: AppAction.auxiliary,
                  icon: const Icon(LucideIcons.refreshCw),
                  label: l.capsuleRefresh,
                  onPressed: busy ? null : () => openCapsule(item),
                ),
                options(
                  item,
                  onOpen: () {
                    if (browser) {
                      setState(() {
                        paused = true;
                      });
                    }
                  },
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
                        : PodBrowser(
                            key: ValueKey(instance),
                            queries: widget.session.queries,
                            pod: item,
                            onFailure: () {
                              if (mounted) setState(() => failed = true);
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
    submit: (fields) {
      if (view == current) run(() => loadView(fields));
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final list = widget.name == null;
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
              filter: searching
                  ? null
                  : TRIconButton(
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
          TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                leading: const Icon(LucideIcons.globe),
                label: Text(l.capsuleInternet),
                description: Text(l.capsuleInternetHint),
                trailing: TRSwitch(
                  checked: item.internet,
                  disabled: busy,
                  semanticLabel: l.capsuleInternet,
                  onCheckedChange: (v) => toggle(item, _Permission.internet, v),
                ),
              ),
              TRNavigationRow.staticContent(
                leading: const Icon(LucideIcons.database),
                label: Text(l.capsulePersonalData),
                description: Text(l.capsulePersonalDataHint),
                trailing: TRSwitch(
                  checked: item.personalData,
                  disabled: busy,
                  semanticLabel: l.capsulePersonalData,
                  onCheckedChange: (v) => toggle(item, _Permission.personalData, v),
                ),
              ),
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
        else if (view case final current?)
          document(current)
        else if (pod == null || busy)
          const LoadingRows(),
      ],
    );
  }
}

// An inert fragment, not a browser. Only explicitly supported elements are
// traversed. No style, event, resource, URL or form destination is interpreted.
class _PodDocument extends StatelessWidget {
  const _PodDocument({required this.html, required this.submit, super.key});
  final String html;
  final ValueChanged<Map<String, String>> submit;

  @override
  Widget build(BuildContext context) => TRFlowColumn.sections(
    mainAxisSize: MainAxisSize.max,
    children: [
      for (final node in parseFragment(html).children)
        if (node.localName == 'form') _PodForm(node, submit) else ..._blocks(context, node),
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
  const _PodForm(this.form, this.submit);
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
            children.add(TRTextField(label: name, initialValue: value, onChanged: (v) => fields[name] = v));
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
