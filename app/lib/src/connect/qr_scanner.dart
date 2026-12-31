import 'package:flutter/widgets.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'invite.dart';
import 'qr_platform.dart' if (dart.library.io) 'qr_platform_io.dart';

typedef ConnectQrBuilder = Widget Function(
  BuildContext context,
  VoidCallback? startScan,
  VoidCallback paste,
  Widget? preview,
  VoidCallback? cancelScan,
);

/// Bind startScan only to a user gesture. Provide bounded space for the
/// preview and keep paste available even when camera access is denied.
class ConnectQrScanner extends StatefulWidget {
  const ConnectQrScanner({
    super.key,
    required this.builder,
    required this.onInvite,
    required this.onInvalid,
    this.onExpired,
    required this.onPaste,
    required this.errorLabel,
  });

  final ConnectQrBuilder builder;
  final ValueChanged<ConnectInvite> onInvite;
  final VoidCallback onInvalid;
  final VoidCallback? onExpired;
  final VoidCallback onPaste;
  final String errorLabel;

  @override
  State<ConnectQrScanner> createState() => _ConnectQrScannerState();
}

class _ConnectQrScannerState extends State<ConnectQrScanner> {
  Object? _session;
  late final AppLifecycleListener _listener;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(onHide: _cancel);
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  void _start() {
    if (mounted && supportsConnectCamera && _session == null) setState(() => _session = Object());
  }

  void _cancel() {
    if (mounted && _session != null) setState(() => _session = null);
  }

  void _paste() {
    _cancel();
    widget.onPaste();
  }

  void _detected(Object session, BarcodeCapture capture) {
    if (!mounted || session != _session) return;
    final codes = capture.barcodes.where((code) => code.format == BarcodeFormat.qrCode);
    if (codes.isEmpty) return;
    _cancel();
    final ConnectInvite invite;
    try {
      invite = ConnectInvite.parse(codes.single.rawValue ?? '');
    } on ConnectInviteExpired {
      (widget.onExpired ?? widget.onInvalid)();
      return;
    } catch (_) {
      widget.onInvalid();
      return;
    }
    widget.onInvite(invite);
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    // The plugin owns and disposes its controller only while mounted.
    final preview = session == null
        ? null
        : MobileScanner(
            key: ObjectKey(session),
            onDetect: (capture) => _detected(session, capture),
            onDetectError: (_, _) {
              if (!mounted || session != _session) return;
              _cancel();
              widget.onInvalid();
            },
            errorBuilder: (_, _) => Text(widget.errorLabel),
          );
    return widget.builder(
      context,
      supportsConnectCamera && session == null ? _start : null,
      _paste,
      preview,
      session == null ? null : _cancel,
    );
  }
}
