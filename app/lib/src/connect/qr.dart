import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:qr/qr.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart' show TRMeasurements, TinyrackTheme, TinyrackThemeData;

import 'invite.dart';

/// A one-time invitation. Supply a localized, non-sensitive image label.
class ConnectInviteQr extends StatefulWidget {
  const ConnectInviteQr({
    super.key,
    required this.link,
    required this.expiresAt,
    required this.semanticsLabel,
  });

  final String link;
  final int expiresAt; // Unix seconds
  final String semanticsLabel;

  @override
  State<ConnectInviteQr> createState() => _ConnectInviteQrState();
}

class _ConnectInviteQrState extends State<ConnectInviteQr> {
  Timer? _timer;
  QrImage? _image;
  int _deadlineMs = 0;
  late final AppLifecycleListener _listener;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(
      onResume: () {
        if (_image != null) setState(_schedule);
      },
    );
    _encode();
  }

  @override
  void didUpdateWidget(ConnectInviteQr oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.link != oldWidget.link || widget.expiresAt != oldWidget.expiresAt) _encode();
  }

  void _encode() {
    _timer?.cancel();
    _image = null;
    try {
      final invite = ConnectInvite.parse(widget.link);
      final expiry = math.min(widget.expiresAt, invite.expiresAt);
      if (expiry <= 0) return;
      _deadlineMs = expiry * 1000;
      if (_remaining <= 0) return;
      _image = QrImage(
        QrCode(payload: QrPayload.fromString(widget.link), errorCorrectLevel: QrErrorCorrectLevel.medium),
      );
    } catch (_) {
      // Neither parser nor encoder diagnostics belong in Flutter error reports.
      return;
    }
    _schedule();
  }

  int get _remaining => _deadlineMs - DateTime.now().millisecondsSinceEpoch;

  void _schedule() {
    _timer?.cancel();
    final ms = _remaining;
    if (ms <= 0) {
      _image = null;
      return;
    }
    // Keep far-future deadlines inside browser timer limits.
    const day = Duration.millisecondsPerDay;
    _timer = Timer(Duration(milliseconds: math.min(ms, day)), () {
      if (ms > day) {
        setState(_schedule);
      } else {
        setState(() => _image = null);
      }
    });
  }

  @override
  void dispose() {
    _listener.dispose();
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null || _remaining <= 0) return const SizedBox.shrink();
    return Semantics(
      image: true,
      label: widget.semanticsLabel.contains('unum://connect/') ? null : widget.semanticsLabel,
      excludeSemantics: true,
      child: CustomPaint(size: const Size.square(TRMeasurements.measureLg), painter: _QrPainter(image)),
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.image);
  final QrImage image;
  // Keep dark modules on a light background even when the app changes theme.
  static final _colors = TinyrackTheme.light().extension<TinyrackThemeData>()!;

  @override
  void paint(Canvas canvas, Size size) {
    const quietZone = 4;
    final count = image.moduleCount;
    final side = size.shortestSide;
    final unit = side / (count + 2 * quietZone);
    final square = Rect.fromCenter(center: size.center(Offset.zero), width: side, height: side);
    final paint = Paint()
      ..isAntiAlias = false
      ..color = _colors.surface;
    canvas.drawRect(square, paint);
    paint.color = _colors.text;
    for (var row = 0; row < count; row++) {
      for (var col = 0; col < count; col++) {
        if (image.isDark(row, col)) {
          canvas.drawRect(
            Rect.fromLTWH(
              square.left + (col + quietZone) * unit,
              square.top + (row + quietZone) * unit,
              unit,
              unit,
            ),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) => image != oldDelegate.image;
}
