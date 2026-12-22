import 'dart:async';

import 'package:flutter/widgets.dart' show IconData;
import 'package:lucide_flutter/lucide_flutter.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../pages/capture_renderer.dart';
import 'feature.dart';

/// Built-in renderer for the bundled server; remote use requires a per-login opt-in.
class CaptureFeature extends PlatformFeature {
  CaptureFeature({this.createRenderer = CaptureRenderer.new, this.timeout = const Duration(seconds: 15)});

  final CaptureRenderer Function() createRenderer;
  final Duration timeout;

  @override
  String get id => 'capsule_capture';
  @override
  String get title => currentMessages.deviceCapsuleCapture;
  @override
  String get description => currentMessages.deviceCapsuleCaptureHint;
  @override
  IconData get icon => LucideIcons.camera;
  @override
  Future<bool> isSupported() => captureSupported();

  _Capture? _active;
  bool get busy => _active != null;

  void cancel({String? id, bool report = false}) {
    final job = _active;
    if (job == null || (id != null && job.id != id)) return;
    _active = null;
    job.stop();
    job.renderer.cancel();
    if (report) job.send(DeviceCaptureWire.result(job.id));
  }

  void reply(String id, String reply) {
    final job = _active;
    if (job != null && job.id == id) job.reply(reply);
  }

  Future<void> start(Map<String, dynamic> message, void Function(Map<String, Object>) send) async {
    final id = message['id'] as String;
    if (busy || (message['bundle'] is Map && message['bundle']['internet'] == true)) {
      send(DeviceCaptureWire.result(id));
      return;
    }
    if (message
        case {
          'bundle': final Map<String, dynamic> bundle,
          'width': final int width,
          'height': final int height,
          'dark': final bool dark,
        }
        when width > 0 && width <= 4096 && height > 0 && height <= 4096) {
      final job = _Capture(id, createRenderer(), send);
      _active = job;
      try {
        final output = await job.renderer
            .render(id: id, bundle: bundle, width: width, height: height, dark: dark, request: job.request)
            .timeout(timeout);
        if (_active != job) return;
        _active = null;
        job.stop();
        send(DeviceCaptureWire.result(id, jpeg: output.jpeg, info: output.info));
      } catch (_) {
        if (_active == job) cancel(report: true);
      }
    } else {
      send(DeviceCaptureWire.result(id));
    }
  }
}

/// Replies only identify the capture, so serialize concurrent page requests.
class _Capture {
  _Capture(this.id, this.renderer, this.send);
  final String id;
  final CaptureRenderer renderer;
  final void Function(Map<String, Object>) send;
  bool _stopped = false;
  Completer<String>? _pending;
  Future<void> _tail = Future.value();

  Future<String> request(String packet) {
    final result = _tail.then((_) async {
      if (_stopped) throw StateError('Capture stopped');
      final pending = _pending = Completer<String>();
      try {
        send(DeviceCaptureWire.request(id, packet));
        return await pending.future;
      } finally {
        _pending = null;
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void reply(String reply) {
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.complete(reply);
  }

  void stop() {
    _stopped = true;
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.completeError(StateError('Capture stopped'));
  }
}
