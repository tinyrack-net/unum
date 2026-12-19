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
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final u = widget.usage;
    final source = u?.measured == true ? l.chatMeasured : l.chatEstimated;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    final percent = NumberFormat.decimalPercentPattern(locale: l.localeName, decimalDigits: 1);
    final totals = u == null ? '' : '${numbers.format(u.used)} / ${numbers.format(u.window)} · $source';
    final label = u == null ? l.chatContext : '${l.chatContext} ${percent.format(u.fraction)} · $totals';
    final title = Text(l.chatContext);
    final details = u == null
        ? Text(l.chatContext)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: TRSpacing.small,
            children: [
              TRText(u.model),
              TRText(totals),
              TRText('${l.chatFixed}: ${numbers.format(u.fixed)}'),
              TRText('${l.chatHistory}: ${numbers.format(u.history)}'),
              TRText('${l.chatCompactAt}: ${numbers.format(u.fixed + u.compactAt)}'),
              TRText(
                '${l.chatWindowSource}: ${switch (u.windowSource) {
                  WindowSource.configured => l.chatConfigured,
                  WindowSource.provider => l.chatProvider,
                  WindowSource.known => l.chatKnown,
                  WindowSource.fallback => l.chatFallback,
                }}',
              ),
            ],
          );
    Widget actions(VoidCallback close) => TRButton(
      onPressed: widget.compact == null || u == null || u.history == 0
          ? null
          : () {
              close();
              widget.compact?.call();
            },
      child: Text(l.commandCompact),
    );
    void drawer() => showTRDrawer<void>(
      context: context,
      builder: (ctx) => TRDrawer(title: title, content: details, actions: actions(() => Navigator.pop(ctx))),
    );
    final small = MediaQuery.sizeOf(context).width < TRBreakpoints.compact;
    if (u != null) widget.onReady?.call(small ? drawer : controller.toggle);
    if (small) return TRChatUsageMeter(value: u?.fraction, label: label, onPressed: drawer);
    return TRPopover(
      controller: controller,
      placement: TRLayerPlacement.topEnd,
      trigger: TRChatUsageMeter(value: u?.fraction, label: label, onPressed: controller.toggle),
      title: title,
      content: details,
      actions: actions(controller.close),
    );
  }
}
