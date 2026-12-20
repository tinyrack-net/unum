import 'dart:async';
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/gestures.dart' show HitTestResult;
import 'package:flutter/widgets.dart';

import 'package:tinyrack_ui/tinyrack_ui.dart' show TRMotion;

import '../session.dart';

/// Lives in the last response footer, which is not mounted until the final
/// text has been revealed. Being mounted alone is not enough: ListView caches
/// offscreen children, and the chat stays mounted underneath other surfaces.
class ResultVisibility extends StatefulWidget {
  const ResultVisibility({
    super.key,
    required this.session,
    required this.id,
    required this.resultSeq,
    required this.refresh,
    required this.child,
  });
  final AppSession session;
  final String id;
  final int resultSeq;
  final VoidCallback refresh;
  final Widget child;

  @override
  State<ResultVisibility> createState() => _ResultVisibilityState();
}

class _ResultVisibilityState extends State<ResultVisibility> with WidgetsBindingObserver {
  bool _queued = false;
  Timer? _retry;
  bool _focused = true;
  ScrollPosition? _position;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.activity.addListener(_schedule);
  }

  @override
  void didUpdateWidget(ResultVisibility oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      oldWidget.session.activity.removeListener(_schedule);
      widget.session.activity.addListener(_schedule);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.of(context, axis: Axis.vertical).position;
    if (_position != position) {
      _position?.removeListener(_schedule);
      _position = position..addListener(_schedule);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _schedule();
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (!mounted || event.viewId != View.of(context).viewId) return;
    _focused = event.state == ViewFocusState.focused;
    if (_focused) _schedule();
  }

  void _schedule([int retries = 2]) {
    if (!mounted || _queued || widget.session.activity[widget.id]?.unread != true) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!mounted ||
          !_focused ||
          !widget.session.activity.alerts.focused ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      final item = widget.session.activity[widget.id];
      if (item == null || !item.unread || item.state != 'idle') return;
      if (_position!.extentAfter > 1 ||
          !TickerMode.valuesOf(context).enabled ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      // A root navigator dialog, the mobile drawer or a fullscreen file preview
      // may obscure the nested chat route even when that route is current.
      final box = context.findRenderObject() as RenderBox;
      if (!box.attached || !box.hasSize || box.size.isEmpty) return;
      final hits = HitTestResult();
      WidgetsBinding.instance.hitTestInView(
        hits,
        box.localToGlobal(box.size.center(Offset.zero)),
        View.of(context).viewId,
      );
      if (!hits.path.any((entry) => entry.target == box)) {
        // The route becomes current before a closing modal barrier disappears.
        // Check again after the transition, without polling while obscured.
        if (retries > 0) {
          _retry?.cancel();
          _retry = Timer(TRMotion.slow, () => _schedule(retries - 1));
        }
        return;
      }
      if (widget.resultSeq < item.resultSeq) {
        widget.refresh();
      } else if (widget.resultSeq == item.resultSeq) {
        widget.session.activity.markRead(widget.id, item.resultSeq);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) {
    if (TickerMode.valuesOf(context).enabled && ModalRoute.isCurrentOf(context) != false) _schedule();
    return Listener(behavior: HitTestBehavior.translucent, child: widget.child);
  }

  @override
  void dispose() {
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _position?.removeListener(_schedule);
    widget.session.activity.removeListener(_schedule);
    super.dispose();
  }
}
