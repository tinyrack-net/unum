import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Coordinates are relative to the entire canvas, including the bars painted
/// by BoxFit.contain. Only the scaled *image* may contribute scroll extent.
class PictureGestures {
  PictureGestures(TickerProvider vsync)
    : motion = AnimationController(vsync: vsync, duration: TRMotion.slow) {
    motion.addListener(_tick);
  }

  static const maxScale = 8.0;
  final transform = TransformationController();
  final AnimationController motion;
  Size _viewport = Size.zero, _image = Size.zero;
  bool _reduceMotion = false;
  final _touches = <int, Offset>{};
  Offset? _swipeStart;
  late Offset _anchor;
  late double _initialScale;
  double? _span;
  late double _from, _to;
  late Offset _origin, _destination;

  double get scale => transform.value.getMaxScaleOnAxis();
  bool get fitted => scale <= 1.001;
  Offset get _center => _viewport.center(Offset.zero);
  Offset get _offset {
    final v = transform.value.getTranslation();
    return Offset(v.x, v.y);
  }

  void dispose() {
    motion.dispose();
    transform.dispose();
  }

  void layout(Size viewport, Size? pixels, bool reduceMotion) {
    _reduceMotion = reduceMotion;
    if (reduceMotion && motion.isAnimating) motion.value = 1;
    if (viewport.isEmpty) return;
    final image = applyBoxFit(BoxFit.contain, pixels ?? viewport, viewport).destination;
    if (viewport == _viewport && image == _image) return;
    // Preserve the normalized image point at the center across a resize or
    // filmstrip toggle. A first decoded frame may also change the bounds.
    final sameViewport = _viewport == viewport;
    final displacement = _offset - _center * (1 - scale);
    final ratio = _image.isEmpty ? 1.0 : image.width / _image.width;
    _viewport = viewport;
    _image = image;
    motion.stop();
    _place(scale, _center * (1 - scale) + displacement * ratio);
    // The first decoded frame can arrive after pinch-down but before the
    // recognizer crosses slop. Never replace the original finger span then.
    if (!sameViewport) _rebase();
  }

  void _place(double zoom, Offset offset) {
    double bound(double value, double viewport, double image) {
      final center = viewport * (1 - zoom) / 2;
      final extent = (image * zoom - viewport) / 2;
      return extent <= 0 ? center : value.clamp(center - extent, center + extent);
    }

    transform.value = Matrix4.diagonal3Values(zoom, zoom, zoom)
      ..setTranslationRaw(
        bound(offset.dx, _viewport.width, _image.width),
        bound(offset.dy, _viewport.height, _image.height),
        0,
      );
  }

  void reset() {
    motion.stop();
    transform.value = Matrix4.identity();
    _rebase();
  }

  void zoom(double target, {Offset? focal}) {
    final point = focal ?? _center;
    final next = target.clamp(1.0, maxScale);
    _animate(next, point - transform.toScene(point) * next);
  }

  void _animate(double target, Offset destination) {
    motion.stop();
    if (_reduceMotion) {
      _place(target, destination);
      return;
    }
    _from = scale;
    _to = target;
    _origin = _offset;
    _destination = destination;
    motion.forward(from: 0);
  }

  void _tick() {
    // Interpolate the unconstrained transform and bound every frame. A short
    // axis stays centered until the zoom actually fills that axis.
    final t = TRMotion.easeOut.transform(motion.value);
    _place(_from + (_to - _from) * t, Offset.lerp(_origin, _destination, t)!);
  }

  void down(PointerDownEvent event) {
    motion.stop();
    _touches[event.pointer] = event.localPosition;
    _swipeStart = _touches.length == 1 && fitted ? event.localPosition : null;
    _rebase();
  }

  void move(PointerMoveEvent event) => _touches[event.pointer] = event.localPosition;

  Offset? release(PointerEvent event) {
    final start = _swipeStart;
    _swipeStart = null;
    _touches.remove(event.pointer);
    _rebase();
    return event is PointerUpEvent && start != null && fitted ? event.localPosition - start : null;
  }

  // Sample before the recognizer crosses touch slop, and again whenever a
  // finger joins/leaves. Never use a clamped intermediate frame as the pinch
  // anchor: that loses the original focal point while an axis is letterboxed.
  void _rebase() {
    _span = null;
    if (_touches.length != 2) return;
    final a = _touches.values.first, b = _touches.values.last;
    _span = (a - b).distance;
    _anchor = transform.toScene((a + b) / 2);
    _initialScale = scale;
  }

  void start(ScaleStartDetails details) {
    motion.stop();
    if (_span != null) return;
    _anchor = transform.toScene(details.localFocalPoint);
    _initialScale = scale;
  }

  void update(ScaleUpdateDetails details) {
    if (details.pointerCount == 1) {
      _place(scale, _offset + details.focalPointDelta);
      return;
    }
    // Wheel and trackpad signals have no corresponding touch positions.
    final span = _span;
    final factor = span != null && span > 0
        ? (_touches.values.first - _touches.values.last).distance / span
        : details.scale;
    final next = (_initialScale * factor).clamp(1.0, maxScale);
    _place(next, details.localFocalPoint - _anchor * next);
  }

  void end(ScaleEndDetails details) {
    if (details.pointerCount != 0 || fitted || _reduceMotion || _span != null) return;
    final velocity = details.velocity.pixelsPerSecond;
    if (velocity.distance < 100) return;
    _animate(scale, _offset + velocity * (motion.duration!.inMilliseconds / 3000));
  }
}
