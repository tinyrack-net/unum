import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

class ContextMeter extends StatefulWidget {
  const ContextMeter({required this.usage, required this.compact, super.key});
  final ContextUsage? usage;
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
    final label = u == null
        ? l.chatContext
        : '${l.chatContext} ${u.percent}% · ${u.used} / ${u.window} · $source';
    final title = Text(l.chatContext);
    final details = u == null
        ? Text(l.chatContext)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: TRSpacing.small,
            children: [
              TRText(u.model),
              TRText('${u.used} / ${u.window} · $source'),
              TRText('${l.chatFixed}: ${u.fixed}'),
              TRText('${l.chatHistory}: ${u.history}'),
              TRText('${l.chatCompactAt}: ${u.fixed + u.compactAt}'),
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
    if (MediaQuery.sizeOf(context).width < 600) {
      return TRChatUsageMeter(
        value: u?.fraction,
        label: label,
        onPressed: () => showTRDrawer<void>(
          context: context,
          builder: (ctx) =>
              TRDrawer(title: title, content: details, actions: actions(() => Navigator.pop(ctx))),
        ),
      );
    }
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
