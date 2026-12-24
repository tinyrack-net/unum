import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

class ContextMeter extends StatefulWidget {
  const ContextMeter({required this.usage, required this.compact, this.onReady, super.key});
  final ContextUsage? usage;
  final ValueChanged<VoidCallback>? onReady;
  final VoidCallback? compact;
  @override
  State<ContextMeter> createState() => _ContextMeterState();
}

class _ContextMeterState extends State<ContextMeter> {
  final controller = TRPopoverController();
  // Drawer routes and anchored overlays live outside the composer's subtree.
  late final _details = ValueNotifier(widget);
  ModalRoute<void>? _drawer;

  @override
  void didUpdateWidget(ContextMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.usage == widget.usage && (oldWidget.compact == null) == (widget.compact == null)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _details.value = widget;
    });
  }

  @override
  void dispose() {
    final route = _drawer;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    _details.dispose();
    controller.dispose();
    super.dispose();
  }

  String _totals(AppLocalizations l, ContextUsage u, NumberFormat numbers) {
    final used = numbers.format(u.used);
    return '${u.measured ? used : l.chatEstimatedUsage(used)} / ${numbers.format(u.window)}';
  }

  Widget _content() => ValueListenableBuilder(
    valueListenable: _details,
    builder: (context, meter, _) {
      final u = meter.usage;
      if (u == null) return const SizedBox.shrink();
      final l = context.l10n;
      final numbers = NumberFormat.decimalPattern(l.localeName);
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: TRLayoutGap.inline,
        children: [
          TRText(u.model),
          TRText(_totals(l, u, numbers)),
          TRText(switch (u.windowSource) {
            WindowSource.configured => l.contextWindowSourceConfigured,
            WindowSource.provider => l.contextWindowSourceProvider,
            WindowSource.known => l.contextWindowSourceKnown,
            WindowSource.fallback => l.contextWindowSourceFallback,
          }),
          TRText('${l.chatFixed}: ${numbers.format(u.fixed)}'),
          TRText('${l.chatHistory}: ${numbers.format(u.history)}'),
          TRText('${l.chatCompactAt}: ${numbers.format(u.fixed + u.compactAt)}'),
        ],
      );
    },
  );

  bool _canCompact(ContextMeter meter) => meter.compact != null && (meter.usage?.history ?? 0) > 0;

  Widget _actions(VoidCallback close) => ValueListenableBuilder(
    valueListenable: _details,
    builder: (context, meter, _) => TRButton(
      onPressed: !_canCompact(meter)
          ? null
          : () {
              if (!mounted || !_canCompact(widget)) return;
              close();
              widget.compact!();
            },
      child: Text(context.l10n.commandCompact),
    ),
  );

  void _showDrawer() => showTRDrawer<void>(
    context: context,
    builder: (ctx) {
      _drawer = ModalRoute.of<void>(ctx);
      return TRDrawer(
        title: Text(ctx.l10n.chatContext),
        content: _content(),
        actions: _actions(() => Navigator.pop(ctx)),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final u = widget.usage;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    final percent = NumberFormat.decimalPercentPattern(locale: l.localeName, decimalDigits: 1);
    final label = u == null
        ? l.chatContext
        : '${l.chatContext} ${percent.format(u.fraction)} · ${_totals(l, u, numbers)}';
    final small = MediaQuery.sizeOf(context).width < TRBreakpoints.compact;
    final open = small ? _showDrawer : controller.toggle;
    if (u != null) widget.onReady?.call(open);
    final trigger = TRChatUsageMeter(value: u?.fraction, label: label, onPressed: open);
    if (small) return trigger;
    return TRPopover(
      controller: controller,
      placement: TRLayerPlacement.topEnd,
      trigger: trigger,
      title: Text(l.chatContext),
      content: _content(),
      actions: _actions(controller.close),
    );
  }
}
