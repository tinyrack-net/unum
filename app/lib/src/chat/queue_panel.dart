import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../widgets.dart' show secondaryActionSize;

/// Render the server snapshot. Menu callbacks and open editors retain the
/// revision they were built with, even if another client changes the queue.
class QueuePanel extends StatefulWidget {
  const QueuePanel({required this.queue, required this.running, required this.onChange, super.key});

  /// Shared rhythm between the popup, the folded queue and the editor.
  static const gap = TRSpacing.small;
  final QueueChanged queue;
  final bool running;
  final ValueChanged<QueueChange>? onChange;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  final _menu = MenuController();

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
    return TRMenu(
      round: true,
      alignmentOffset: const Offset(0, QueuePanel.gap),
      trailingAction: TRIconButton(
        uiSize: size,
        label: paused ? l.commonResume : l.commonPause,
        icon: Icon(paused ? LucideIcons.play : LucideIcons.pause),
        onPressed: onChange == null
            ? null
            : () => onChange(QueueChange(queue.revision, paused ? QueueAction.resume : QueueAction.pause)),
      ),
      controller: _menu,
      uiSize: size,
      layerSize: const TRLayerSize(
        width: TRLayerWidth.matchAnchor(),
        height: TRLayerHeight.content(max: TRMeasurements.measureXl),
      ),
      trigger: Row(
        spacing: TRSpacing.small,
        children: [
          Icon(
            paused
                ? LucideIcons.pause
                : next?.steer == true
                ? LucideIcons.zap
                : LucideIcons.listOrdered,
          ),
          if (!narrow)
            Text(title)
          else
            Semantics(label: title, excludeSemantics: true, child: Text('${items.length}')),
          Expanded(
            child: TRText(preview, variant: TRTextVariant.bodySm, color: TRTextColor.muted, truncate: true),
          ),
          if (!narrow && next != null && next.attachments.isNotEmpty) const Icon(LucideIcons.paperclip),
          const Icon(LucideIcons.chevronUp),
        ],
      ),
      menuChildren: [
        TRNavigationGroup(children: [for (final (index, item) in items.indexed) _row(context, item, index)]),
      ],
    );
  }

  Widget _row(BuildContext context, QueuedMessage item, int index) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final names = item.attachments.map((a) => a.name).join(', ');
    void change(QueueAction action, {String? text, int? to}) =>
        onChange?.call(QueueChange(queue.revision, action, id: item.id, text: text, index: to));
    Future<void> edit() async {
      if (!mounted) return;
      if (_menu.isOpen) _menu.close();
      var value = item.text;
      final result = await showTRDialog<String>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, update) => TRDialog(
            title: Text(l.chatQueueEdit),
            content: TRSettingsForm(
              children: [
                TRTextField(
                  initialValue: item.text,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 6,
                  keyboardType: TextInputType.multiline,
                  onChanged: (v) => update(() => value = v),
                ),
                if (names.isNotEmpty) TRText(names, color: TRTextColor.muted),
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
                  onPressed: value.trim().isEmpty && item.attachments.isEmpty
                      ? null
                      : () => Navigator.pop(c, value.trim()),
                  child: Text(l.commonSave),
                ),
              ],
            ),
          ),
        ),
      );
      if (result != null && result != item.text) change(QueueAction.edit, text: result);
    }

    // The action owns its square hit area. Only the editable label needs
    // navigation insets; the menu layer already supplies its outer gutter.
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
            leading: item.steer
                ? TRTooltip(message: l.chatSteer, child: const Icon(LucideIcons.zap))
                : TRText('${index + 1}', variant: TRTextVariant.caption, color: TRTextColor.muted),
            label: Text(item.text.isEmpty ? names : item.text, maxLines: 1, overflow: TextOverflow.ellipsis),
            description: names.isEmpty || item.text.isEmpty
                ? null
                : Text(names, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
        TRMenu.icon(
          uiSize: secondaryActionSize(context),
          enabled: onChange != null,
          label: l.chatQueueOptions,
          icon: const Icon(LucideIcons.ellipsis),
          menuChildren: [
            if (!item.steer)
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.zap),
                onPressed: () => change(QueueAction.steer),
                child: Text(l.chatSteer),
              ),
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.pencil),
              onPressed: edit,
              child: Text(l.commonEdit),
            ),
            if (index > 0)
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.arrowUp),
                onPressed: () => change(QueueAction.move, to: index - 1),
                child: Text(l.chatMoveUp),
              ),
            if (index + 1 < queue.pending.length)
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.arrowDown),
                onPressed: () => change(QueueAction.move, to: index + 1),
                child: Text(l.chatMoveDown),
              ),
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.trash2),
              onPressed: () => change(QueueAction.remove),
              child: Text(l.commonDelete),
            ),
          ],
        ),
      ],
    );
  }
}
