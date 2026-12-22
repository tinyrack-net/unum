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
    with LiveResources, SettingsAsyncAction<CapsulesSettings>, _PodManagement {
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
    search.dispose();
    super.dispose();
  }

  @override
  void settled() {
    if (widget.name != null && viewing && pods != null) {
      final updated = pods!.where((v) => v.id == widget.name).firstOrNull;
      if (updated?.revision != pod?.revision) {
        viewing = false;
        view = null;
        pod = updated;
        if (updated == null) error = context.l10n.capsuleUnavailable;
      }
    }
  }

  @override
  void initState() {
    super.initState();
    pods = widget.session.queries.peek(Queries.capsuleLibrary);
    // Only restore the editor from cache. Never execute a cached view or grant.
    if (widget.name case final name?) {
      pod = pods?.where((item) => item.id == name && !item.hasView).firstOrNull;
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
        if (busy) throw const RetryResource();
        final previous = pods;
        final library = await widget.session.queries.fresh(Queries.capsuleLibrary);
        if (!mounted) return;
        if (busy || previous != pods) throw const RetryResource();
        setState(() {
          pods = library;
          error = null;
        });
      });
    }
  }

  // A retry always resolves the current revision and starts a new read.
  Future<void> reload() => run(() async {
    view = null;
    viewing = false;
    final list = widget.name == null
        ? await widget.session.queries.fetch(Queries.capsuleLibrary)
        : await widget.session.queries.fresh(Queries.capsuleLibrary);
    if (!mounted) return;
    pods = list;
    if (widget.name == null) return;
    pod = list.where((p) => p.id == widget.name).firstOrNull;
    if (pod == null) {
      error = context.l10n.capsuleUnavailable;
      return;
    }
    if (!pod!.hasView) return;
    browserAvailable = pod!.hasBrowser && await podBrowserAvailable();
  });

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
        widget.session.queries.invalidate([Queries.capsuleLibrary, Queries.capsules]);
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
        final list = await widget.session.queries.fresh(Queries.capsuleLibrary);
        if (!mounted) return;
        final updated = list.where((p) => p.id == current.id).firstOrNull;
        if (updated == null || updated.revision != current.revision + 1 || !updated.canRunBrowser) {
          error = context.l10n.capsuleChanged;
          return;
        }
        pod = updated;
        pods = list;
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
                  appearance: TRAppearance.ghost,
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
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              spacing: TRSpacing.medium,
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
                      padding: const EdgeInsets.all(TRSpacing.large),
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
    final term = search.text.trim().toLowerCase();
    final matches = term.isEmpty
        ? pods
        : pods
              ?.where((item) => [item.title, item.description].any((s) => s.toLowerCase().contains(term)))
              .toList();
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
        _CapsuleGrid(items: items, options: options, open: busy ? null : launch);
    return SettingsPage(
      tools: list
          ? BrowseTools(
              controller: search,
              placeholder: l.capsuleSearch,
              changed: (_) => setState(() {}),
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: searching
                  ? null
                  : TRIconButton(
                      appearance: TRAppearance.ghost,
                      icon: Icon(upload.icon),
                      label: upload.label,
                      onPressed: upload.onPressed,
                    ),
            )
          : null,
      pattern: list
          ? Collection(
              create: (
                label: l.capsuleCreate,
                invoke: busy ? null : () => createCapsule(context, widget.session),
              ),
              secondary: [upload],
            )
          : const Detail(),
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
        if (list)
          ...settingsCollection(
            items: matches,
            error: error,
            skeleton: grid(),
            empty: term.isEmpty
                ? SettingsEmptyState.action(
                    l.capsulesEmpty,
                    description: l.capsulesCreateHint,
                    onPressed: () => createCapsule(context, widget.session),
                  )
                : SettingsEmptyState.action(
                    l.capsuleNoResults,
                    description: l.filesClear,
                    onPressed: () => setState(search.clear),
                  ),
            content: (items) => [grid(items)],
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
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: TRSpacing.large,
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
    final role = switch (tag) {
      'h1' => TRTextVariant.headingLg,
      'h2' => TRTextVariant.headingMd,
      _ => TRTextVariant.body,
    };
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.medium,
      children: children,
    );
  }
}
