import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Restored transcripts open at the end. Only live, incremental growth is
/// tracked over time. Flutter owns drag, wheel and ballistic activities.
class TranscriptController extends ScrollController {
  TranscriptController({required this.follow, required this.live}) : super(keepScrollOffset: false);

  final bool Function() follow;
  final bool Function() live;
  bool get atTail => !hasClients || !position.hasContentDimensions || position.extentAfter <= 1;
  bool reduceMotion = false;
  // Consumed once by the new conversation's keyed viewport, before paint.
  double? restoreOffset;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    final initial = restoreOffset;
    restoreOffset = null;
    return _TranscriptPosition(
      physics: physics,
      context: context,
      oldPosition: oldPosition,
      owner: this,
      initialPixels: initial ?? 0,
    );
  }
}

class _TranscriptPosition extends ScrollPositionWithSingleContext {
  _TranscriptPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    required super.initialPixels,
    required this.owner,
  }) : super(keepScrollOffset: false);
  final TranscriptController owner;
  bool _scheduled = false;
  double? _viewport;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final resized = _viewport != viewportDimension;
    _viewport = viewportDimension;
    if (owner.follow() &&
        activity is IdleScrollActivity &&
        maxScrollExtent.isFinite &&
        pixels != maxScrollExtent) {
      final gap = maxScrollExtent - pixels;
      if (!haveDimensions ||
          resized ||
          owner.reduceMotion ||
          !owner.live() ||
          gap < 0 ||
          gap > viewportDimension) {
        correctPixels(maxScrollExtent);
        return false;
      }
      // Beginning an activity dispatches notifications. Never do so in layout.
      if (!_scheduled) {
        _scheduled = true;
        SchedulerBinding.instance.addPostFrameCallback((time) {
          _scheduled = false;
          if (!owner.positions.contains(this) ||
              !owner.follow() ||
              activity is! IdleScrollActivity ||
              extentAfter <= 0) {
            return;
          }
          beginActivity(_FollowActivity(this, time));
        });
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// Track changing targets with one ticker. Each increment contributes a
/// short, time-based glide, including when several lines arrive mid-glide.
class _FollowActivity extends ScrollActivity {
  _FollowActivity(_TranscriptPosition position, this._last) : super(position) {
    _ticker = position.context.vsync.createTicker(_tick)..start();
  }
  late final Ticker _ticker;
  Duration _last;
  Duration _remaining = Duration.zero;
  double? _target;

  @override
  bool get isScrolling => true;
  @override
  bool get shouldIgnorePointer => false;
  @override
  double get velocity => 0;

  void _tick(Duration _) {
    final pos = delegate as _TranscriptPosition;
    if (!pos.owner.follow()) {
      pos.goIdle();
      return;
    }
    final now = SchedulerBinding.instance.currentFrameTimeStamp;
    final dt = now - _last;
    _last = now;
    final end = pos.maxScrollExtent;
    if (_target != end) {
      _target = end;
      _remaining = TRMotion.slow;
    }
    final gap = end - pos.pixels;
    final finish = dt >= _remaining || gap <= 0 || gap > pos.viewportDimension || pos.owner.reduceMotion;
    final next = finish ? end : pos.pixels + gap * dt.inMicroseconds / _remaining.inMicroseconds;
    _remaining -= dt;
    pos.setPixels(next);
    if (finish && _ticker.isActive) pos.goIdle();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}
