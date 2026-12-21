import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:go_router/go_router.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'pod_browser.dart';
import 'settings_page.dart';

class PodsPage extends StatefulWidget {
  const PodsPage({required this.session, this.id, this.leading, super.key});
  final AppSession session;
  final String? id;
  final Widget? leading;

  @override
  State<PodsPage> createState() => _PodsPageState();
}

class _PodsPageState extends State<PodsPage> with SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<PodSummary>? pods;
  PodSummary? pod;
  PodView? view;

  @override
  void initState() {
    super.initState();
    reload();
  }

  // A retry always resolves the current revision and starts a new read.
  void reload() => run(() async {
    view = null;
    final list = await widget.session.api.pods();
    if (!mounted) return;
    pods = list;
    if (widget.id == null) return;
    pod = list.where((p) => p.id == widget.id).firstOrNull;
    if (pod == null) {
      error = context.l10n.podUnavailable;
      return;
    }
    if (!kIsWeb || !pod!.hasBrowser) await loadView();
  });

  Future<void> changePermission(PodSummary current, bool enabled, {required bool browser}) async {
    if (enabled) {
      if (browser ? !kIsWeb || !current.hasBrowser || current.capsuleNames : current.browser) return;
      final l = context.l10n;
      final confirmed = await confirmSettingsDanger(
        context,
        title: browser ? l.podBrowser : l.podNames,
        description: browser ? l.podBrowserWarning : l.podNamesWarning,
        action: browser ? l.podBrowserGrant : l.podGrant,
      );
      if (!confirmed) return;
    }
    if (!mounted || busy || pod != current) return;
    await run(() async {
      view = null;
      await widget.session.api.setPodPermissions(
        current,
        capsuleNames: browser ? current.capsuleNames : enabled,
        browser: browser ? enabled : current.browser,
      );
      pod = null;
    });
    if (mounted && error == null) reload();
  }

  Future<void> openBrowser(PodSummary current) async {
    if (busy || current != pod || !current.browser || current.capsuleNames) return;
    final api = widget.session.api;
    final route = MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => _PodViewer(api: api, pod: current),
    );
    await Navigator.of(context, rootNavigator: true).push(route);
    await route.completed;
    if (mounted) reload();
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
      if (mounted) error = context.l10n.podChanged;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final list = widget.id == null;
    return SettingsPage(
      pattern: list ? const Collection() : const Detail(),
      leading: widget.leading,
      title: Text(pod?.title ?? l.settingsPods),
      error: error,
      retry: list ? reload : null,
      children: [
        if (pod case final item?)
          TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                leading: const Icon(LucideIcons.shield),
                label: Text(l.podNames),
                description: Text(item.browser && !item.capsuleNames ? l.podDisableBrowser : l.podNamesHint),
                trailing: TRSwitch(
                  checked: item.capsuleNames,
                  disabled: busy || (item.browser && !item.capsuleNames),
                  semanticLabel: l.podNames,
                  onCheckedChange: (v) => changePermission(item, v, browser: false),
                ),
              ),
              // Existing grants can also be revoked on non-web clients.
              if ((kIsWeb && item.hasBrowser) || item.browser)
                TRNavigationRow.staticContent(
                  leading: const Icon(LucideIcons.globe),
                  label: Text(l.podBrowser),
                  description: Text(
                    item.capsuleNames && !item.browser ? l.podDisableNames : l.podBrowserHint,
                  ),
                  trailing: TRSwitch(
                    checked: item.browser,
                    disabled: busy || (item.capsuleNames && !item.browser),
                    semanticLabel: l.podBrowser,
                    onCheckedChange: (v) => changePermission(item, v, browser: true),
                  ),
                ),
            ],
          ),
        if (list)
          ...settingsCollection(
            items: pods,
            error: error,
            skeleton: const LoadingRows(
              leading: Icon(LucideIcons.box),
              trailing: Icon(LucideIcons.chevronRight),
            ),
            empty: SettingsEmptyState(l.podsEmpty),
            content: (items) => [
              TRNavigationGroup(
                children: [
                  for (final item in items)
                    TRNavigationRow(
                      leading: const Icon(LucideIcons.box),
                      label: Text(item.title),
                      onPressed: () => context.go(Routes.detail(SettingsCategory.pods, item.id)),
                    ),
                ],
              ),
            ],
          )
        else if (error != null)
          TRButton(onPressed: reload, child: Text(l.podReload))
        else if (pod case final item? when kIsWeb && item.hasBrowser)
          TRButton(
            onPressed: !busy && item.browser && !item.capsuleNames ? () => openBrowser(item) : null,
            child: Text(l.podOpen),
          )
        else if (view case final current?)
          _PodDocument(
            key: ObjectKey(current),
            html: current.html,
            submit: (fields) {
              if (view == current) run(() => loadView(fields));
            },
          )
        else
          const LoadingRows(),
      ],
    );
  }
}

class _PodViewer extends StatefulWidget {
  const _PodViewer({required this.api, required this.pod});
  final CoreApi api;
  final PodSummary pod;

  @override
  State<_PodViewer> createState() => _PodViewerState();
}

class _PodViewerState extends State<_PodViewer> {
  bool failed = false;

  @override
  Widget build(BuildContext context) => TRSurface.page(
    child: SafeArea(
      child: Column(
        children: [
          TRPaneHeader(
            leading: TRIconButton(
              appearance: TRAppearance.ghost,
              icon: const Icon(LucideIcons.arrowLeft),
              label: context.l10n.commonBack,
              onPressed: () => Navigator.maybePop(context),
            ),
            title: Text(widget.pod.title),
          ),
          Expanded(
            child: failed
                ? Center(child: TRText(context.l10n.podBrowserStopped))
                : PodBrowser(
                    api: widget.api,
                    pod: widget.pod,
                    onFailure: () {
                      if (mounted) setState(() => failed = true);
                    },
                  ),
          ),
        ],
      ),
    ),
  );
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
