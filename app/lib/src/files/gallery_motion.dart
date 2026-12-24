import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'preview.dart';
import 'source.dart';
import 'thumbnail.dart';

/// Displacement of the selected page in viewport widths. Rebase on selection
/// so that the incoming page starts exactly where the drag left it.
class GalleryMotion {
  GalleryMotion(TickerProvider vsync, this.files, this.commit)
    : position = AnimationController(vsync: vsync, value: 0, lowerBound: -1, upperBound: 1);

  final List<FileSource> files;
  final ValueChanged<int> commit;
  final AnimationController position;
  int? _outgoing;
  FileSource? _snapshot;
  Preview? _still;
  final _warm = <int, ValueNotifier<ui.Image?>>{};

  // Keep only adjacent, bounded first frames. Never speculatively open a
  // media session or fetch a large original. Ignore late reads after eviction.
  void prepare(int index) {
    for (final i in _warm.keys.toList()) {
      if ((i - index).abs() > 1) _evict(i);
    }
    for (final i in [index - 1, index + 1]) {
      if (i < 0 || i >= files.length || _warm.containsKey(i)) continue;
      final file = files[i];
      if (!raster(file)) continue;
      if (file.thumbnail == null && (file.size == null || file.size! > 256 * 1024)) continue;
      final slot = _warm[i] = ValueNotifier<ui.Image?>(null);
      unawaited(
        galleryThumbnail(file).then((image) {
          if (_warm[i] == slot) {
            slot.value = image;
          } else {
            image?.dispose();
          }
        }),
      );
    }
  }

  // An old index may now describe a different image, even mid-swipe.
  void replace(List<FileSource> next) {
    _tracking = false;
    _clear();
    position.value = 0;
    for (final i in _warm.keys.toList()) {
      _evict(i);
    }
    files
      ..clear()
      ..addAll(next);
  }

  void _evict(int i) {
    final slot = _warm.remove(i)!;
    slot.value?.dispose();
    slot.dispose();
  }

  bool raster(FileSource file) =>
      const {'jpg', 'jpeg', 'gif', 'webp', 'png'}.contains(file.extension) ||
      const {'image/png', 'image/jpeg', 'image/webp', 'image/gif'}.contains(file.mime);

  Widget firstFrame(int index, Widget child) {
    final warm = _warm[index];
    if (warm == null) return child;
    return ValueListenableBuilder(
      valueListenable: warm,
      builder: (_, image, _) => image == null ? child : RawImage(image: image, fit: BoxFit.contain),
    );
  }

  Widget loading(int index) =>
      _warm.containsKey(index) ? placeholder(index) : const Center(child: TRSpinner());

  Widget placeholder(int index, {FileSource? snapshot}) {
    const loading = Center(child: TRSpinner());
    final warm = _warm[index];
    if (warm == null || snapshot != null) {
      return FileThumbnail(source: snapshot ?? files[index], fallback: loading);
    }
    return ValueListenableBuilder(
      valueListenable: warm,
      builder: (_, image, _) => image == null ? loading : RawImage(image: image, fit: BoxFit.contain),
    );
  }

  double _start = 0;
  bool _tracking = false;
  bool _reduced = false;
  bool get reduced => _reduced;

  set reduced(bool value) {
    _reduced = value;
    if (value && position.isAnimating) {
      position.value = 0;
      _clear();
    }
  }

  void dispose() {
    for (final i in _warm.keys.toList()) {
      _evict(i);
    }
    position.dispose();
  }

  void select(int from, int to, Preview? current, [double velocity = 0]) {
    final command = !_tracking && !position.isAnimating && position.value == 0;
    _tracking = false;
    final step = (to - from).sign;
    if (step != 0) {
      _outgoing = from;
      _still = current?.kind == FileKind.image ? current : null;
      _snapshot = current == null ? null : FileSource.memory(current.file.name, current.data);
      position.value = position.value + step;
      commit(to);
    }
    if (reduced || position.value == 0) {
      position.value = 0;
      _clear();
      return;
    }
    if (command) {
      position.animateTo(0, duration: TRMotion.normal * 2, curve: TRMotion.easeOut).then((_) => _clear());
      return;
    }
    position
        .animateWith(
          SpringSimulation(
            SpringDescription.withDampingRatio(mass: 1, stiffness: 850, ratio: 1),
            position.value,
            0,
            velocity.clamp(-8, 8),
            snapToEnd: true,
          ),
        )
        .then((_) => _clear());
  }

  void _clear() {
    _outgoing = null;
    _still = null;
    _snapshot = null;
  }

  void begin() {
    position.stop();
    _tracking = true;
    _start = position.value;
  }

  void drag(int index, double delta) {
    if (!_tracking) return;
    final value = _start + delta;
    final edge = value > 0 ? index == 0 : index == files.length - 1;
    position.value = edge ? value / (3 + value.abs() * 4) : value;
  }

  void end(int index, Preview? current, double speed, double width, {bool cancel = false}) {
    if (!_tracking) return;
    final offset = position.value;
    final direction = cancel
        ? 0
        : speed.abs() >= 500
        ? speed.sign.toInt()
        : offset.abs() >= .3
        ? offset.sign.toInt()
        : 0;
    // A flick back towards the origin cancels instead of skipping across it.
    final outgoing = _outgoing;
    final target = direction * offset < 0
        ? index
        : outgoing != null && (outgoing - index).sign == -direction
        ? outgoing
        : (index - direction).clamp(0, files.length - 1);
    select(index, target, current, speed / width);
  }

  Widget swipeTarget(int index, Preview? current, Widget child) =>
      _SwipeTarget(motion: this, index: index, current: current, child: child);

  Widget viewport(int index, Preview? current, Widget child, {bool Function()? fitted}) =>
      _Viewport(motion: this, index: index, current: current, fitted: fitted, child: child);
}

class _Viewport extends StatefulWidget {
  const _Viewport({
    required this.motion,
    required this.index,
    required this.current,
    required this.fitted,
    required this.child,
  });
  final GalleryMotion motion;
  final int index;
  final Preview? current;
  final bool Function()? fitted;
  final Widget child;
  @override
  State<_Viewport> createState() => _ViewportState();
}

class _ViewportState extends State<_Viewport> {
  GalleryMotion get motion => widget.motion;
  double get width => context.size!.width;
  Offset? origin;
  VelocityTracker? velocity;
  final fingers = <int>{};
  bool trackpad = false;

  void pan(PointerPanZoomUpdateEvent e) {
    if (e.scale != 1 || !widget.fitted!()) {
      if (trackpad) finish(0, true);
      trackpad = false;
      return;
    }
    if (!trackpad) {
      if (e.pan.dx.abs() < kTouchSlop || e.pan.dx.abs() < e.pan.dy.abs() * 1.5) return;
      trackpad = true;
      motion.begin();
    }
    motion.drag(widget.index, e.pan.dx / width);
  }

  void finish([double speed = 0, bool cancel = false]) {
    if (!mounted) return;
    motion.end(widget.index, widget.current, speed, width, cancel: cancel);
    origin = null;
    velocity = null;
  }

  // InteractiveViewer owns the scale recognizer. Observe the same pointer
  // stream outside the moving layer, never competing with pinch or zoomed pan.
  void down(PointerDownEvent e) {
    fingers.add(e.pointer);
    if (e.buttons != kPrimaryButton || fingers.length != 1 || !widget.fitted!()) {
      finish(0, true);
      return;
    }
    origin = e.position;
    velocity = VelocityTracker.withKind(e.kind)..addPosition(e.timeStamp, e.position);
    if (motion.position.isAnimating) motion.begin();
  }

  void move(PointerMoveEvent e) {
    final start = origin;
    if (start == null) return;
    velocity!.addPosition(e.timeStamp, e.position);
    final delta = e.position - start;
    if (!motion._tracking) {
      if (delta.distance < kTouchSlop) return;
      if (delta.dx.abs() < delta.dy.abs() * 1.5 || !widget.fitted!()) {
        origin = null;
        return;
      }
      motion.begin();
    }
    motion.drag(widget.index, delta.dx / width);
  }

  void up(PointerEvent e) {
    fingers.remove(e.pointer);
    velocity?.addPosition(e.timeStamp, e.position);
    finish(velocity?.getVelocity().pixelsPerSecond.dx ?? 0, e is PointerCancelEvent);
  }

  @override
  Widget build(BuildContext context) {
    final pages = ClipRect(
      child: AnimatedBuilder(
        animation: motion.position,
        child: RepaintBoundary(child: widget.child),
        builder: (context, child) {
          final offset = motion.position.value;
          final side = -offset.sign.toInt();
          final previous = motion._outgoing;
          final returning = previous != null && (previous - widget.index).sign == side;
          final other = returning ? previous : widget.index + side;
          final still = returning ? motion._still : null;
          return Stack(
            fit: StackFit.expand,
            children: [
              FractionalTranslation(translation: Offset(offset, 0), child: child),
              if (side != 0 && other >= 0 && other < motion.files.length)
                IgnorePointer(
                  child: ExcludeSemantics(
                    child: FractionalTranslation(
                      translation: Offset(offset + side, 0),
                      child: RepaintBoundary(
                        child: still != null
                            ? Image.memory(
                                still.data,
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) => const SizedBox.shrink(),
                              )
                            : motion.placeholder(other, snapshot: returning ? motion._snapshot : null),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
    if (widget.fitted != null) {
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerPanZoomUpdate: pan,
        onPointerPanZoomEnd: (_) {
          if (trackpad) finish();
          trackpad = false;
        },
        onPointerDown: down,
        onPointerMove: move,
        onPointerUp: up,
        onPointerCancel: up,
        child: pages,
      );
    }
    return motion.swipeTarget(widget.index, widget.current, pages);
  }
}

/// Let child recognizers win for selection, scrolling, sliders and buttons.
/// Only touch swipes should page a document; mouse drags can select text.
class _SwipeTarget extends StatefulWidget {
  const _SwipeTarget({required this.motion, required this.index, required this.current, required this.child});
  final GalleryMotion motion;
  final int index;
  final Preview? current;
  final Widget child;
  @override
  State<_SwipeTarget> createState() => _SwipeTargetState();
}

class _SwipeTargetState extends State<_SwipeTarget> {
  double distance = 0;
  double get width => context.size!.width;

  @override
  Widget build(BuildContext context) => GestureDetector(
    supportedDevices: const {PointerDeviceKind.touch},
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    dragStartBehavior: DragStartBehavior.down,
    onHorizontalDragStart: (_) {
      distance = 0;
      widget.motion.begin();
    },
    onHorizontalDragUpdate: (d) {
      distance += d.delta.dx;
      widget.motion.drag(widget.index, distance / width);
    },
    onHorizontalDragEnd: (d) =>
        widget.motion.end(widget.index, widget.current, d.primaryVelocity ?? 0, width),
    onHorizontalDragCancel: () {
      if (mounted) widget.motion.end(widget.index, widget.current, 0, width, cancel: true);
    },
    child: widget.child,
  );
}
