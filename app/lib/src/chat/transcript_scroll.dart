import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'transcript_extent.dart';

enum TranscriptScrollMode { anchored, following, detached }

/// Restored transcripts open at the end. Only live, incremental growth is
/// tracked over time. Flutter owns drag, wheel and ballistic activities.
class TranscriptController extends ScrollController {
  TranscriptController({required this.follow, required this.live}) : super(keepScrollOffset: false);

  final bool Function() follow;
  final bool Function() live;
  bool get atTail => !hasClients || !position.hasContentDimensions || position.extentAfter <= 1;
  bool reduceMotion = false;

  // The latest turn spans lazy rows on either side of the center. While it fits,
  // maxScrollExtent is exactly the prompt's top offset, not the reply end.
  // Read the measured extent during layout, including token-only updates
  // that do not rebuild the transcript. Never store a second follow flag.
  ({TranscriptExtent row, double available})? page;
  // The trailing sliver reads this after both lists have measured their rows.
  // A single aggregate accounts for the prompt even when it is offscreen.
  double get pageSpace {
    final current = page;
    if (current == null) return 0;
    return (current.available - current.row.height).clamp(0.0, current.available);
  }

  // The prompt stays at the top until the current turn outgrows the viewport.
  double get promptOffset {
    final current = page;
    final end = position.maxScrollExtent;
    if (current == null) return end;
    final overflow = (current.row.height - current.available).clamp(0.0, double.infinity);
    return (end - overflow).clamp(position.minScrollExtent, end);
  }

  double historyVisibility(double gap) {
    if (positions.length != 1 || !position.hasContentDimensions) return 1;
    return ((promptOffset - offset) / gap).clamp(0.0, 1.0);
  }

  TranscriptScrollMode get mode {
    if (!follow()) return TranscriptScrollMode.detached;
    final current = page;
    return current != null && current.row.height <= current.available + 0.5
        ? TranscriptScrollMode.anchored
        : TranscriptScrollMode.following;
  }

  /// Start before the new layout so idle correction cannot consume the
  /// transition. A fresh viewport has no previous frame to animate from.
  /// The activity belongs to this position, never to a future conversation.
  void moveToTail({bool sent = false}) {
    if (positions.length != 1 || !follow()) return;
    (position as _TranscriptPosition).moveToTail(sent);
  }

  // A centered viewport clamps its computed end to zero. With a short
  // tail the real end can be negative (part of the history is visible).
  // The trailing sliver supplies it during the same layout pass.
  double? centeredEnd;

  // Rows before the center grow upward. While the reader toggles one, move the
  // viewport by the same amount in that layout so its header stays in place.
  final _toggled = <TranscriptExtent>{};
  double _shift = 0;

  void holdTop(TranscriptExtent row) => _toggled.add(row);
  void releaseTops() => _toggled.clear();
  void reverseResized(TranscriptExtent row, double delta) {
    if (_toggled.contains(row)) _shift -= delta;
  }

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

  void moveToTail(bool sent) {
    if (owner.reduceMotion) {
      goIdle();
      if (hasContentDimensions && pixels != maxScrollExtent) jumpTo(maxScrollExtent);
      return;
    }
    // A fling hands off directly to another scrolling activity. Flutter only
    // clears direction on a non-scrolling activity, so otherwise the first
    // animated pixel looks like a manual drag and detaches the new turn.
    updateUserScrollDirection(ScrollDirection.idle);
    beginActivity(_TurnActivity(this, sent));
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final end = owner.centeredEnd;
    if (end != null && end < 0 && maxScrollExtent == 0) {
      maxScrollExtent = end.clamp(minScrollExtent, 0.0);
    }
    final shift = owner._shift;
    owner._shift = 0;
    if (shift != 0 && hasPixels) {
      final target = (pixels + shift).clamp(minScrollExtent, maxScrollExtent);
      if (target != pixels) {
        correctPixels(target);
        return false;
      }
    }
    final resized = _viewport != viewportDimension;
    _viewport = viewportDimension;
    final mode = owner.mode;
    if (mode != TranscriptScrollMode.detached &&
        (activity is IdleScrollActivity ||
            (mode == TranscriptScrollMode.anchored && activity is _FollowActivity)) &&
        maxScrollExtent.isFinite &&
        pixels != maxScrollExtent) {
      final gap = maxScrollExtent - pixels;
      if (mode == TranscriptScrollMode.anchored ||
          !haveDimensions ||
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
              owner.mode != TranscriptScrollMode.following ||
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

/// Animate the question, not a snapshot of the reply end. As geometry
/// changes, spend only the remaining fraction of the curve on the new gap.
/// Overflow accumulated during the turn is handed to the stream follower.
class _TurnActivity extends ScrollActivity {
  _TurnActivity(_TranscriptPosition position, this.sent) : super(position) {
    _ticker = position.context.vsync.createTicker(_tick)..start();
  }
  final bool sent;
  late final Ticker _ticker;
  double _progress = 0;
  Duration _delay = Duration.zero;

  @override
  bool get isScrolling => true;
  @override
  bool get shouldIgnorePointer => false;
  @override
  double get velocity => 0;

  void _tick(Duration elapsed) {
    final pos = delegate as _TranscriptPosition;
    if (!pos.owner.follow()) {
      pos.goIdle();
      return;
    }
    final target = sent ? pos.owner.promptOffset : pos.maxScrollExtent;
    final duration = sent ? TRMotion.normal * 2 : TRMotion.normal;
    final curve = sent ? Curves.easeInOutCubic : TRMotion.standard;
    // Layout of a complex answer can stall the first frames. If the clock
    // skipped the entire visible middle of a send, paint its midpoint once
    // and run the remaining half on vsync. Never slow normal frames or jumps.
    if (sent && _progress < .05 && elapsed - _delay > duration * .75 && !pos.owner.reduceMotion) {
      _delay = elapsed - duration ~/ 2;
    }
    final progress = pos.owner.reduceMotion
        ? 1.0
        : curve.transform(((elapsed - _delay).inMicroseconds / duration.inMicroseconds).clamp(0.0, 1.0));
    final fraction = (progress - _progress) / (1 - _progress);
    _progress = progress;
    pos.setPixels(progress == 1 ? target : pos.pixels + (target - pos.pixels) * fraction);
    if (progress == 1 && _ticker.isActive) {
      if (pos.extentAfter > 0 && pos.owner.mode == TranscriptScrollMode.following) {
        pos.beginActivity(_FollowActivity(pos, SchedulerBinding.instance.currentFrameTimeStamp));
      } else {
        pos.goIdle();
      }
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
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
    if (pos.owner.mode != TranscriptScrollMode.following) {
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
