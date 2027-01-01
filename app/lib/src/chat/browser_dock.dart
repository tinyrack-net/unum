import '../product_layout.dart' show AppGap;

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../text_roles.dart';
import '../control_sizes.dart';
import '../ui_policy.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';
import 'browser_stream.dart';
import 'browser_viewer.dart';

/// Discover tabs independently of the sheet. The composer only inserts a
/// floating panel (and its gap) when at least one trigger is visible.
class BrowserTabsScope extends StatefulWidget {
  const BrowserTabsScope({
    super.key,
    required this.api,
    required this.id,
    required this.changes,
    required this.builder,
  });
  final CoreApi? api;
  final String? id;
  final Stream<void> changes;
  final Widget Function(List<BrowserTab>) builder;

  @override
  State<BrowserTabsScope> createState() => _BrowserTabsScopeState();
}

class _BrowserTabsScopeState extends State<BrowserTabsScope> {
  List<BrowserTab> tabs = const [];
  Timer? timer;
  int revision = 0;
  late StreamSubscription<void> updates;

  // Polling metadata must not rebuild an unchanged composer or disturb focus.
  bool matches(List<BrowserTab> next) {
    if (tabs.length != next.length) return false;
    for (final (index, current) in tabs.indexed) {
      final other = next[index];
      if (current.id != other.id ||
          current.origin != other.origin ||
          current.blockedOrigin != other.blockedOrigin ||
          current.manual != other.manual ||
          current.label != other.label ||
          !listEquals(current.activity, other.activity)) {
        return false;
      }
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    updates = widget.changes.listen((_) => refresh());
    refresh();
  }

  @override
  void didUpdateWidget(BrowserTabsScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.changes != widget.changes) {
      unawaited(updates.cancel());
      updates = widget.changes.listen((_) => refresh());
    }
    if (oldWidget.id != widget.id || oldWidget.api != widget.api) {
      tabs = const [];
      refresh();
    }
  }

  Future<void> refresh() async {
    timer?.cancel();
    final turn = ++revision;
    final id = widget.id;
    final api = widget.api;
    if (id == null || api == null) return;
    try {
      if (!TickerMode.getValuesNotifier(context).value.enabled) return;
      final next = await api.browserTabs(id);
      if (mounted && turn == revision && !matches(next)) {
        setState(() => tabs = next);
      }
    } on Exception {
      if (mounted && turn == revision && tabs.isNotEmpty) setState(() => tabs = const []);
    } finally {
      if (mounted && turn == revision) timer = Timer(const Duration(seconds: 4), refresh);
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    unawaited(updates.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(tabs);
}

/// A passive frame is never a control surface. Only the sealed viewer accepts input.
class BrowserDock extends StatefulWidget {
  const BrowserDock({
    super.key,
    required this.api,
    required this.id,
    this.stop,
    this.full = false,
    this.initial,
    this.changes,
    this.tabs = const [],
    this.dismiss,
  });
  final CoreApi api;
  final String id;
  final VoidCallback? stop, dismiss;
  final bool full;
  final String? initial;
  final Stream<void>? changes;
  final List<BrowserTab> tabs;
  @override
  State<BrowserDock> createState() => _BrowserDockState();
}

class _BrowserDockState extends State<BrowserDock> {
  List<BrowserTab> liveTabs = const [];
  List<BrowserTab> get tabs => widget.full ? liveTabs : widget.tabs;
  String? selected;
  bool taking = false;
  BrowserTab? get tab => tabs.where((t) => t.id == selected).firstOrNull ?? tabs.firstOrNull;
  StreamSubscription<void>? updates;
  int revision = 0;
  bool unavailable = false;
  @override
  void initState() {
    super.initState();
    selected = widget.initial;
    if (widget.full) {
      updates = widget.changes?.listen((_) => refresh());
      refresh();
    }
  }

  @override
  void dispose() {
    unawaited(updates?.cancel());
    super.dispose();
  }

  Future<void> refresh() async {
    if (taking) return;
    final turn = ++revision;
    try {
      final next = await widget.api.browserTabs(widget.id);
      if (!mounted || turn != revision) return;
      setState(() {
        unavailable = false;
        liveTabs = next;
      });
    } on Exception {
      if (mounted && turn == revision) setState(() => unavailable = true);
    }
  }

  Future<void> take() async {
    final target = tab;
    if (taking || target == null || target.manual) return;
    revision++;
    setState(() => taking = true);
    try {
      await widget.api.takeBrowser(widget.id, target.id);
      if (!mounted) return;
      if (widget.full) {
        Navigator.of(context).pop();
      } else {
        widget.dismiss?.call();
      }
    } on Exception {
      if (!mounted) return;
      TRToast.show(context, message: context.l10n.commonUnavailable);
      setState(() => taking = false);
      if (widget.full) unawaited(refresh());
    }
  }

  void watch() {
    final dock = widget;
    final initial = tab?.id;
    dock.dismiss?.call();
    showTRViewer<void>(
      context: context,
      builder: (_) =>
          BrowserDock(api: dock.api, id: dock.id, full: true, initial: initial, changes: dock.changes),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = tab, l = context.l10n;
    final size = UnumSize.queueAction(context);
    final strip = TRTabs.pills(
      uiSize: size,
      semanticLabel: l.settingsBrowser,
      value: t?.id,
      onValueChange: (value) => setState(() => selected = value),
      tabs: [for (final item in tabs) TRTabsTab(value: item.id, label: item.label, disabled: taking)],
    );
    final notice = t == null
        ? null
        : t.blockedOrigin.isNotEmpty
        ? l.browserNavigationBlocked(t.blockedOrigin)
        : t.origin.isEmpty
        ? l.browserEmptyHint
        : null;
    final canTake = t != null && !t.manual && !taking && !unavailable;
    final activity = (t?.activity ?? const <String>[]).reversed
        .map(
          (action) => switch (action) {
            'open' => l.activityOpenAWebsite,
            'click' => l.activitySelectAnItemOnThePage,
            'type' => l.activityEnterInformationOnThePage,
            'key' => l.activityPressAKey,
            'scroll' => l.activityScrollThroughThePage,
            'back' => l.activityReturnToThePreviousPage,
            'read' => l.activityReadThePage,
            _ => null,
          },
        )
        .whereType<String>()
        .toList();
    final summary = activity.isEmpty
        ? null
        : Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(child: AppText.support(activity.first, maxLines: 2, overflow: TextOverflow.ellipsis)),
              TRIconButton(
                uiSize: size,
                appearance: AppAction.auxiliary,
                label: l.chatActivity,
                icon: const Icon(LucideIcons.history),
                onPressed: () => showTRDialog<void>(
                  context: context,
                  builder: (context) => TRDialog(
                    title: Text(l.chatActivity),
                    description: Text(t!.label),
                    content: TRDividedRows(
                      children: [
                        for (final entry in activity) TRNavigationRow.staticContent(label: Text(entry)),
                      ],
                    ),
                    actions: TRButton(
                      appearance: AppAction.cancel,
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(l.windowClose),
                    ),
                  ),
                ),
              ),
            ],
          );
    if (widget.full) {
      return TRSurface.page(
        child: SafeArea(
          child: TRViewerFrame(
            header: TRPaneHeader.standard(
              leading: TRPaneLeading.icon(
                label: l.browserMinimize,
                icon: LucideIcons.x,
                onPressed: () => Navigator.of(context).pop(),
              ),
              title: t == null
                  ? TRPaneTitle.text(l.browserLiveBrowserPage)
                  : TRPaneTitle.custom(BrowserSite(t.origin)),
              paneActions: [
                TRPaneAction(
                  label: l.browserTake,
                  intent: AppAction.commit,
                  onPressed: canTake ? take : null,
                ),
              ],
            ),
            body: Column(
              children: [
                if (tabs.isNotEmpty) strip,
                Expanded(
                  child: SizedBox.expand(
                    child: unavailable
                        ? Center(
                            child: TRButton(
                              appearance: AppAction.retry,
                              onPressed: refresh,
                              child: Text(l.routerRetry),
                            ),
                          )
                        : notice != null
                        ? Center(child: Text(notice, textAlign: TextAlign.center))
                        : t == null || t.manual || taking
                        ? Center(child: AppText.secondary(l.browserProtected))
                        : _Observation(
                            key: ValueKey(t.id),
                            api: widget.api,
                            id: widget.id,
                            tab: t.id,
                            ended: refresh,
                          ),
                  ),
                ),
              ],
            ),
            toolbar: summary,
          ),
        ),
      );
    }
    if (t == null) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppGap.of(context).inline,
      children: [
        strip,
        AppText.label(t.origin.isEmpty ? l.browserEmpty : t.origin, truncate: true),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: TRMeasurements.measureMd),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: notice != null
                ? Center(child: Text(notice, textAlign: TextAlign.center))
                : t.manual || taking
                ? Center(child: AppText.secondary(l.browserProtected))
                : _Preview(
                    key: ValueKey((widget.id, t.id, t.origin)),
                    api: widget.api,
                    id: widget.id,
                    tab: t.id,
                  ),
          ),
        ),
        ?summary,
        TRActionGroup(
          alignment: WrapAlignment.end,
          children: [
            if (widget.stop != null)
              TRIconButton(
                uiSize: size,
                appearance: AppAction.auxiliary,
                label: l.chatStop,
                icon: const Icon(LucideIcons.square),
                onPressed: widget.stop,
              ),
            if (AppUiPolicy.of(context).drawer)
              TRIconButton(
                uiSize: size,
                appearance: AppAction.alternative,
                icon: const Icon(LucideIcons.maximize),
                label: l.requestOpenBrowser,
                onPressed: taking ? null : watch,
              )
            else
              TRButton(
                uiSize: size,
                appearance: AppAction.alternative,
                leading: const Icon(LucideIcons.maximize),
                onPressed: taking ? null : watch,
                child: Text(l.requestOpenBrowser),
              ),
            TRButton(
              uiSize: size,
              intent: AppAction.commit,
              onPressed: canTake ? take : null,
              child: Text(l.browserTake),
            ),
          ],
        ),
      ],
    );
  }
}

/// Mounted only inside the open sheet; switching tabs drops the old pixels.
class _Preview extends StatefulWidget {
  const _Preview({super.key, required this.api, required this.id, required this.tab});
  final CoreApi api;
  final String id, tab;
  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  Timer? timer;
  Uint8List? frame;
  bool loading = true;
  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    Uint8List? next;
    try {
      if (TickerMode.getValuesNotifier(context).value.enabled) {
        next = await widget.api.browserPreview(widget.id, widget.tab);
      }
    } on Exception {
      // A protected page must not retain its last successful frame.
    }
    if (!mounted) return;
    setState(() {
      loading = false;
      frame = next;
    });
    timer = Timer(const Duration(seconds: 2), refresh);
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => frame == null
      ? Center(child: loading ? const TRSpinner() : AppText.secondary(context.l10n.browserProtected))
      : Image.memory(frame!, fit: BoxFit.contain, semanticLabel: context.l10n.browserLiveBrowserPage);
}

class _Observation extends StatefulWidget {
  const _Observation({
    super.key,
    required this.api,
    required this.id,
    required this.tab,
    required this.ended,
  });
  final CoreApi api;
  final String id, tab;
  final VoidCallback ended;
  @override
  State<_Observation> createState() => _ObservationState();
}

class _ObservationState extends State<_Observation> {
  ui.Image? image;
  BrowserLink link = BrowserLink.connecting;
  bool decoding = false;
  late final decoder = BrowserDecoder(show, () {
    decoding = false;
    stream.send('ack');
  });
  late final BrowserStream stream = BrowserStream.observer(
    connect: () => widget.api.watchBrowserSocket(widget.id, widget.tab),
    onFrame: (frame) {
      decoding = true;
      decoder.add(frame);
    },
    protected: () {
      decoder.reset();
      if (decoding) stream.send('ack');
      decoding = false;
      show(null);
    },
    onLink: (next) {
      if (!mounted || link == next) return;
      link = next;
      if (next != BrowserLink.live) {
        decoder.reset();
        decoding = false;
        show(null);
      }
      if (next == BrowserLink.ended) widget.ended();
    },
  );
  @override
  void initState() {
    super.initState();
    stream.watch();
  }

  void show(ui.Image? next) {
    final old = image;
    setState(() => image = next);
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }

  @override
  void dispose() {
    decoder.reset();
    stream.close();
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (image != null) {
      return Semantics(
        label: l.browserLiveBrowserPage,
        image: true,
        child: RawImage(image: image, fit: BoxFit.contain),
      );
    }
    return Center(
      child: switch (link) {
        BrowserLink.connecting => Text(l.browserConnectingToTheBrowser),
        BrowserLink.failed || BrowserLink.ended || BrowserLink.elsewhere => TRButton(
          appearance: AppAction.alternative,
          onPressed: stream.retry,
          child: Text(l.routerRetry),
        ),
        BrowserLink.live => Text(l.browserProtected),
      },
    );
  }
}
