import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

/// The composer dock grows upwards. No overlay, modal barrier or second preview.
class QueuePanel extends StatefulWidget {
  const QueuePanel({required this.queue, required this.running, required this.onChange, super.key});

  static const gap = TRSpacing.small;
  final QueueChanged queue;
  final bool running;
  final ValueChanged<QueueChange>? onChange;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  bool _expanded = false;
  QueueChanged? _dragSnapshot;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final items = queue.pending;
    // Keep the queue controls on the same scale as the adaptive composer actions.
    final size = switch (TRUiDensityScope.resolveSize(context, null)) {
      TRUiSize.xl => TRUiSize.lg,
      TRUiSize.lg => TRUiSize.md,
      TRUiSize.md || TRUiSize.sm => TRUiSize.sm,
    };
    final paused = queue.paused;
    final narrow = MediaQuery.sizeOf(context).width < TRBreakpoints.compact;
    final title = '${paused ? l.chatQueuePaused : l.chatQueue} · ${items.length}';
    final next = items.where((m) => m.steer && widget.running && !paused).firstOrNull ?? items.firstOrNull;
    final toggle = Semantics(
      expanded: _expanded,
      child: TRButton(
        uiSize: size,
        onPressed: () => setState(() => _expanded = !_expanded),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: TRSpacing.small,
          children: [
            if (!paused) const Icon(LucideIcons.listOrdered),
            if (!paused && (_expanded || !narrow))
              Text(title)
            else
              Semantics(label: title, excludeSemantics: true, child: Text('${items.length}')),
            if (!paused)
              Expanded(
                child: _expanded || next == null
                    ? const SizedBox.shrink()
                    : TRText(
                        _label(next),
                        variant: TRTextVariant.bodySm,
                        color: TRTextColor.muted,
                        truncate: true,
                      ),
              ),
            TRDisclosureIndicator(open: _expanded, upward: true, uiSize: size),
          ],
        ),
      ),
    );
    final view = MediaQueryData.fromView(View.of(context));
    final visible = view.size.height - view.viewInsets.bottom - view.padding.vertical;
    return TextFieldTapRegion(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (paused)
            // Keep both pills flush even when the translated action wraps.
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: QueuePanel.gap,
                children: [
                  toggle,
                  Expanded(
                    child: TRButton(
                      uiSize: size,
                      multiline: true,
                      onPressed: onChange == null
                          ? null
                          : () => onChange(QueueChange(queue.revision, QueueAction.resume)),
                      child: Text(l.chatQueueResume, textAlign: TextAlign.center),
                    ),
                  ),
                ],
              ),
            )
          else
            toggle,
          TRDisclosureRegion(
            open: _expanded && items.isNotEmpty,
            child: Padding(
              padding: const EdgeInsets.only(top: QueuePanel.gap),
              child: TRUiDensityScope(
                controlSize: size,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: (visible - TRMeasurements.measureLg).clamp(
                      TRMeasurements.measureXs,
                      TRMeasurements.measureSm,
                    ),
                  ),
                  child: ReorderableListView.builder(
                    primary: false,
                    shrinkWrap: true,
                    buildDefaultDragHandles: false,
                    itemCount: items.length,
                    itemBuilder: (context, index) => _row(context, items[index], index),
                    onReorderStart: (_) => _dragSnapshot = queue,
                    onReorderItem: (from, to) {
                      if (from == to || !identical(queue, _dragSnapshot) || !identical(queue, widget.queue)) {
                        return;
                      }
                      onChange?.call(
                        QueueChange(queue.revision, QueueAction.move, id: items[from].id, index: to),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _label(QueuedMessage item) =>
      item.text.isNotEmpty ? item.text : item.attachments.map((a) => a.name).join(', ');

  Widget _row(BuildContext context, QueuedMessage item, int index) {
    final l = context.l10n;
    final queue = widget.queue;
    final onChange = widget.onChange;
    final steering = widget.running && !queue.paused;
    final names = item.attachments.map((a) => a.name).join(', ');
    void change(QueueAction action, {int? to}) =>
        onChange?.call(QueueChange(queue.revision, action, id: item.id, index: to));
    void edit() => change(QueueAction.beginEdit);
    void remove() => change(QueueAction.remove);
    final menu = MenuController();
    return Row(
      key: ValueKey(item.id),
      children: [
        if (queue.pending.length > 1)
          ReorderableDragStartListener(
            index: index,
            enabled: onChange != null,
            child: TRIconButton(
              label: l.chatQueueOptions,
              appearance: TRAppearance.ghost,
              icon: const Icon(LucideIcons.gripVertical),
              onPressed: onChange == null ? null : () => menu.open(),
            ),
          ),
        Expanded(
          child: TRContextMenu(
            controller: menu,
            enabled: onChange != null,
            menuChildren: [
              if (!item.steer && steering)
                TRMenuItem(onPressed: () => change(QueueAction.steer), child: Text(l.chatSteer)),
              TRMenuItem(onPressed: edit, child: Text(l.commonEdit)),
              if (index > 0)
                TRMenuItem(
                  onPressed: () => change(QueueAction.move, to: index - 1),
                  child: Text(l.chatMoveUp),
                ),
              if (index + 1 < queue.pending.length)
                TRMenuItem(
                  onPressed: () => change(QueueAction.move, to: index + 1),
                  child: Text(l.chatMoveDown),
                ),
              TRMenuItem(onPressed: remove, child: Text(l.commonDelete)),
            ],
            child: TRNavigationRow(
              compact: true,
              alignToControl: true,
              disclosure: false,
              onPressed: onChange == null ? null : edit,
              label: Text(_label(item), maxLines: 1, overflow: TextOverflow.ellipsis),
              description: item.steer && steering
                  ? Text(l.chatSteerPending)
                  : names.isEmpty || item.text.isEmpty
                  ? null
                  : Text(names, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ),
        TRIconButton(
          appearance: TRAppearance.ghost,
          label: l.commonDelete,
          icon: const Icon(LucideIcons.x),
          onPressed: onChange == null ? null : remove,
        ),
      ],
    );
  }
}

/// Replaces the send controls in the composer slot. Editing cannot submit a turn.
class QueueEditor extends StatelessWidget {
  const QueueEditor({
    required this.item,
    required this.controller,
    required this.focus,
    required this.enabled,
    required this.onSave,
    required this.onCancel,
    required this.onStop,
    super.key,
  });
  final QueuedMessage item;
  final TextEditingController controller;
  final FocusNode focus;
  final bool enabled;
  final VoidCallback onSave, onCancel;
  final VoidCallback? onStop;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TextFieldTapRegion(
      child: TRSurface(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TRText(l.chatQueueEdit, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                ),
                if (onStop != null)
                  TRIconButton(
                    label: l.chatStop,
                    icon: const Icon(LucideIcons.square),
                    appearance: TRAppearance.ghost,
                    onPressed: onStop,
                  ),
                TRIconButton(
                  label: l.commonCancel,
                  icon: const Icon(LucideIcons.x),
                  appearance: TRAppearance.ghost,
                  onPressed: enabled ? onCancel : null,
                ),
              ],
            ),
            if (item.attachments.isNotEmpty)
              TRText(
                item.attachments.map((a) => a.name).join(', '),
                variant: TRTextVariant.caption,
                truncate: true,
              ),
            ValueListenableBuilder(
              valueListenable: controller,
              builder: (context, value, _) => TRTextField(
                controller: controller,
                focusNode: focus,
                readOnly: !enabled,
                minLines: 1,
                maxLines: 5,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                trailingAction: TRFieldAction(
                  label: l.commonSave,
                  icon: LucideIcons.check,
                  onPressed: enabled && (value.text.trim().isNotEmpty || item.attachments.isNotEmpty)
                      ? onSave
                      : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
