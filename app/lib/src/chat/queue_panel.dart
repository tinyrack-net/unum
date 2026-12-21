import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../widgets.dart' show secondaryActionSize;

/// Render the server snapshot. Menu callbacks and open editors retain the
/// revision they were built with, even if another client changes the queue.
class QueuePanel extends StatefulWidget {
  const QueuePanel({
    required this.queue,
    required this.dockHeight,
    required this.running,
    required this.onChange,
    super.key,
  });

  /// Shared rhythm between the popup, the folded queue and the editor.
  static const gap = TRSpacing.small;
  final QueueChanged queue;
  final double dockHeight;
  final bool running;
  final ValueChanged<QueueChange>? onChange;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  final _panel = TRPopoverController();

  @override
  void dispose() {
    _panel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final items = queue.pending;
    final size = secondaryActionSize(context);
    final paused = queue.paused;
    final narrow = MediaQuery.sizeOf(context).width < TRBreakpoints.compact;
    final title = '${paused ? l.chatQueuePaused : l.chatQueue} · ${items.length}';
    // Steers are consumed before follow-ups while the agent is running.
    final next = items.where((m) => m.steer && widget.running && !paused).firstOrNull ?? items.firstOrNull;
    final preview = next == null
        ? ''
        : next.text.isNotEmpty
        ? next.text
        : next.attachments.map((a) => a.name).join(', ');
    // Reserve the editor even when a short queue would fit below the trigger.
    final view = MediaQueryData.fromView(View.of(context));
    final visible = view.size.height - view.viewInsets.bottom - view.padding.vertical;
    final available = visible - widget.dockHeight - TRMeasurements.headerHeight - QueuePanel.gap;
    final toggle = TRButton(
      uiSize: size,
      onPressed: _panel.toggle,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: TRSpacing.small,
        children: [
          if (!paused) const Icon(LucideIcons.listOrdered),
          if (!narrow && !paused)
            Text(title)
          else
            Semantics(label: title, excludeSemantics: true, child: Text('${items.length}')),
          if (!paused)
            Expanded(
              child: TRText(preview, variant: TRTextVariant.bodySm, color: TRTextColor.muted, truncate: true),
            ),
          if (!paused && !narrow && next != null && next.attachments.isNotEmpty)
            const Icon(LucideIcons.paperclip),
          const Icon(LucideIcons.chevronUp),
        ],
      ),
    );
    final resume = TRButton(
      uiSize: size,
      multiline: true,
      onPressed: onChange == null ? null : () => onChange(QueueChange(queue.revision, QueueAction.resume)),
      child: Text(l.chatQueueResume),
    );
    return TRPopover(
      controller: _panel,
      placement: TRLayerPlacement.topStart,
      layerSize: const TRLayerSize(width: TRLayerWidth.matchAnchor()),
      trigger: Row(
        spacing: QueuePanel.gap,
        children: [
          if (paused) ...[toggle, Expanded(child: resume)] else Expanded(child: toggle),
        ],
      ),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: (available - const EdgeInsets.all(TRSpacing.large).vertical).clamp(
            TRMeasurements.measureXs,
            TRMeasurements.measureXl,
          ),
        ),
        child: TRScrollArea(
          primary: false,
          child: TRNavigationGroup(
            children: [for (final (index, item) in items.indexed) _row(context, item, index)],
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, QueuedMessage item, int index) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final canSteer = !item.steer && widget.running && !queue.paused;
    final names = item.attachments.map((a) => a.name).join(', ');
    QueueChange change(QueueAction action, {String? text, int? to}) =>
        QueueChange(queue.revision, action, id: item.id, text: text, index: to);
    Future<void> edit() async {
      if (!mounted) return;
      _panel.close();
      var value = item.text;
      final result = await showTRDialog<QueueChange>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, update) => TRDialog(
            title: Text(l.chatQueueOptions),
            content: TRSettingsForm(
              children: [
                TRTextField(
                  initialValue: item.text,
                  minLines: 2,
                  maxLines: 6,
                  keyboardType: TextInputType.multiline,
                  onChanged: (v) => update(() => value = v),
                ),
                if (names.isNotEmpty) TRText(names, color: TRTextColor.muted),
                if (value == item.text && (canSteer || queue.pending.length > 1))
                  TRNavigationGroup(
                    children: [
                      if (canSteer)
                        TRNavigationRow(
                          disclosure: false,
                          label: Text(l.chatSteer),
                          onPressed: () => Navigator.pop(c, change(QueueAction.steer)),
                        ),
                      if (index > 0)
                        TRNavigationRow(
                          disclosure: false,
                          leading: const Icon(LucideIcons.arrowUp),
                          label: Text(l.chatMoveUp),
                          onPressed: () => Navigator.pop(c, change(QueueAction.move, to: index - 1)),
                        ),
                      if (index + 1 < queue.pending.length)
                        TRNavigationRow(
                          disclosure: false,
                          leading: const Icon(LucideIcons.arrowDown),
                          label: Text(l.chatMoveDown),
                          onPressed: () => Navigator.pop(c, change(QueueAction.move, to: index + 1)),
                        ),
                    ],
                  ),
              ],
            ),
            actions: Wrap(
              spacing: TRSpacing.small,
              children: [
                TRButton(
                  appearance: TRAppearance.ghost,
                  onPressed: () => Navigator.pop(c),
                  child: Text(l.commonCancel),
                ),
                TRButton(
                  intent: TRIntent.primary,
                  onPressed: value.trim() == item.text || (value.trim().isEmpty && item.attachments.isEmpty)
                      ? null
                      : () => Navigator.pop(c, change(QueueAction.edit, text: value.trim())),
                  child: Text(l.commonSave),
                ),
              ],
            ),
          ),
        ),
      );
      if (result != null && mounted) onChange?.call(result);
    }

    return Row(
      key: ValueKey(item.id),
      spacing: TRSpacing.extraSmall,
      children: [
        Expanded(
          child: TRNavigationRow(
            compact: true,
            alignToControl: true,
            disclosure: false,
            onPressed: onChange == null ? null : edit,
            leading: TRText('${index + 1}', variant: TRTextVariant.caption, color: TRTextColor.muted),
            label: Text(item.text.isEmpty ? names : item.text, maxLines: 1, overflow: TextOverflow.ellipsis),
            description: item.steer && widget.running && !queue.paused
                ? Text(l.chatSteerPending)
                : names.isEmpty || item.text.isEmpty
                ? null
                : Text(names, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
        TRIconButton(
          uiSize: secondaryActionSize(context),
          appearance: TRAppearance.ghost,
          label: l.commonDelete,
          icon: const Icon(LucideIcons.x),
          onPressed: onChange == null ? null : () => onChange(change(QueueAction.remove)),
        ),
      ],
    );
  }
}
