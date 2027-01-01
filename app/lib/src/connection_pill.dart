import 'product_layout.dart' show AppGap;

import 'dart:async';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'action_roles.dart';
import 'shell_layout.dart';
import 'l10n/localization.dart';

enum _Phase { hidden, reconnecting, retry, restored }

class ConnectionPill extends StatefulWidget {
  const ConnectionPill({required this.offline, required this.onRetry, required this.onDetails, super.key});

  final bool offline;
  final VoidCallback onRetry;
  final VoidCallback onDetails;

  @override
  State<ConnectionPill> createState() => _ConnectionPillState();
}

class _ConnectionPillState extends State<ConnectionPill> {
  _Phase _phase = _Phase.hidden;
  Size? _restoredSize;
  Timer? _notice;
  Timer? _retry;

  @override
  void initState() {
    super.initState();
    if (widget.offline) _start();
  }

  void _start() {
    _phase = _Phase.hidden;
    _notice = Timer(const Duration(seconds: 1), () => setState(() => _phase = _Phase.reconnecting));
    _retry = Timer(const Duration(seconds: 10), () => setState(() => _phase = _Phase.retry));
  }

  @override
  void didUpdateWidget(ConnectionPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offline == widget.offline) return;
    _notice?.cancel();
    _retry?.cancel();
    if (widget.offline) {
      _start();
    } else if (_phase != _Phase.hidden) {
      // Keep the last painted footprint, including the optional retry action.
      final box = context.findRenderObject();
      _restoredSize = box is RenderBox && box.hasSize ? box.size : null;
      _phase = _Phase.restored;
      _notice = Timer(const Duration(seconds: 1), () => setState(() => _phase = _Phase.hidden));
    }
  }

  @override
  void dispose() {
    _notice?.cancel();
    _retry?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_phase == _Phase.hidden) return const SizedBox.shrink();
    final l = context.l10n;
    final size = ShellLayout.statusSize(context);
    return TRSurface.overlay(
      child: Semantics(
        liveRegion: true,
        child: _phase == _Phase.restored
            ? Semantics(
                label: l.connectionRestored,
                excludeSemantics: true,
                child: ExcludeFocus(
                  child: IgnorePointer(
                    child: SizedBox.fromSize(
                      size: _restoredSize,
                      child: TRButton(
                        uiSize: size,
                        leading: const Icon(LucideIcons.check),
                        onPressed: widget.onDetails,
                        child: Text(l.connectionRestored),
                      ),
                    ),
                  ),
                ),
              )
            : Wrap(
                alignment: WrapAlignment.center,
                spacing: AppGap.of(context).action,
                runSpacing: AppGap.of(context).action,
                children: [
                  Semantics(
                    hint: l.outageDetails,
                    child: TRButton(
                      uiSize: size,
                      leading: TRSpinner(uiSize: size.visual),
                      onPressed: widget.onDetails,
                      child: Text(l.connectionReconnecting),
                    ),
                  ),
                  if (_phase == _Phase.retry)
                    TRButton(
                      uiSize: size,
                      appearance: AppAction.retry,
                      onPressed: widget.onRetry,
                      child: Text(l.routerRetry),
                    ),
                ],
              ),
      ),
    );
  }
}
