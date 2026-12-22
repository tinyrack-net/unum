import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

const _channel = MethodChannel('net.tinyrack.unum/capsule-capture');

Future<bool> captureSupported() async {
  if (kIsWeb) return false;
  try {
    return await _channel.invokeMethod<bool>('supported').timeout(const Duration(seconds: 2)) ?? false;
  } on Exception {
    return false;
  }
}

Future<String> _shell(Map<String, dynamic> bundle) async {
  final actions = bundle['actions'] ?? const [];
  if ((bundle['internet'] ?? false) != false ||
      actions is! List ||
      actions.length > 12 ||
      !actions.every((a) => a is Map) ||
      !['html', 'js', 'css'].every((k) => bundle[k] is String)) {
    throw const FormatException('Invalid offline capture bundle');
  }
  final bytes = utf8.encode(jsonEncode({...bundle, 'internet': false, 'actions': actions}));
  if (bytes.length > 512 * 1024) throw const FormatException('Capture bundle too large');
  final [host, action, layout, shell] = await Future.wait([
    for (final name in ['pod_host', 'pod_action', 'pod_layout', 'capture_renderer'])
      rootBundle.loadString('web/$name.js'),
  ]);
  // Only packaged scripts become executable here. The bundle crosses the
  // parser as base64 data, including selectors and synthetic input values.
  final script = shell.replaceFirst('/*ACTION*/null', action).replaceFirst('/*LAYOUT*/null', layout);
  return '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src about:; img-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'; connect-src 'none'">
<style>html{color-scheme:light dark}body{margin:0}iframe{display:block;width:100vw;height:100vh;border:none}</style></head>
<body><script>${host.replaceAll('</script>', r'<\/script>')}</script>
<script data-bundle="${base64Encode(bytes)}">${script.replaceAll('</script>', r'<\/script>')}</script></body></html>''';
}

String staticFileShell(
  String document, {
  required bool dark,
  required bool thumbnail,
  bool snapshot = false,
}) {
  // Only the trusted parent signals readiness. Never install pod_host, a
  // message listener, or a reply path. File bytes are data, not shell markup.
  final data = base64Encode(utf8.encode(document));
  return '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src about:; img-src data:; font-src data:; form-action 'none'; base-uri 'none'">
<style>body{margin:0}iframe{display:block;width:100vw;height:100vh;border:none}</style></head>
<body><script>
const frame = document.createElement('iframe');
frame.setAttribute('sandbox', '');
frame.style.colorScheme = '${dark ? 'dark' : 'light'}';
frame.referrerPolicy = 'no-referrer';
if ($thumbnail) frame.setAttribute('inert','');
frame.srcdoc = new TextDecoder().decode(Uint8Array.from(atob('$data'), c=>c.charCodeAt(0)));
frame.onload = () => {
  const channel = window.UnumCapsule || window.chrome?.webview || window.webkit?.messageHandlers?.UnumCapsule;
  ${snapshot ? "setTimeout(() => channel.postMessage('done:{}'), 150);" : "channel.postMessage('ready');"}
};
document.body.append(frame);
</script></body></html>''';
}

typedef _Shot = ({String jpeg, Map<String, dynamic> info});

class CaptureRenderer {
  // One native surface and one inbound MethodChannel handler per isolate.
  static _Capture? _active;
  _Capture? _owned;

  static int _snapshotId = 0;
  Future<Uint8List?> staticThumbnail(String document, {required bool dark}) async {
    if (_active != null || !await captureSupported() || _active != null) return null;
    final shot = await _run(
      _Capture('file-${++_snapshotId}', null, dark),
      Future.value(staticFileShell(document, dark: dark, thumbnail: true, snapshot: true)),
      512,
      512,
    );
    return base64Decode(shot.jpeg);
  }

  Future<({String jpeg, Map<String, dynamic> info})> render({
    required String id,
    required Map<String, dynamic> bundle,
    required int width,
    required int height,
    required bool dark,
    required Future<String> Function(String) request,
  }) async {
    if (kIsWeb) throw UnsupportedError('Native capture unavailable');
    if (_active != null) throw StateError('Capture busy');
    if (id.isEmpty || id.length > 128 || width < 1 || width > 4096 || height < 1 || height > 4096) {
      throw ArgumentError('Invalid capture parameters');
    }
    return _run(_Capture(id, request, dark), _shell(bundle), width, height);
  }

  Future<_Shot> _run(_Capture job, Future<String> shell, int width, int height) async {
    _active = _owned = job;
    try {
      unawaited(job.start(shell, width, height));
      return await job.result.future.timeout(const Duration(seconds: 10));
    } finally {
      _owned = null;
      try {
        await job.close();
      } finally {
        _active = null;
      }
    }
  }

  void cancel() => _owned?.fail(StateError('Capture cancelled'));
}

class _Capture {
  _Capture(this.id, this.request, this.dark);
  final String id;
  final Future<String> Function(String)? request;
  final bool dark;
  final result = Completer<_Shot>();
  bool started = false, closed = false, pending = false, taking = false;
  int calls = 0;
  bool get live => !closed && !result.isCompleted;

  void fail(Object error) {
    if (live) result.completeError(error);
  }

  Future<void> start(Future<String> shell, int width, int height) async {
    try {
      final html = await shell;
      if (!live) return;
      _channel.setMethodCallHandler(message);
      started = true;
      await _channel.invokeMethod<void>('start', {
        'id': id,
        'html': html,
        'width': width,
        'height': height,
        'dark': dark,
      });
    } catch (e) {
      fail(e);
    }
  }

  Future<void> message(MethodCall call) async {
    final args = call.arguments;
    if (!live || call.method != 'message' || args is! Map || args['id'] != id) return;
    try {
      final data = args['data'];
      if (data is! String || data == 'stopped' || data.length > 70000 || pending || taking) {
        throw StateError('Capture bridge stopped');
      }
      if (data.startsWith('done:')) {
        taking = true;
        final info = jsonDecode(data.substring(5)) as Map<String, dynamic>;
        info['requests'] = calls;
        info['dark'] = dark;
        final bytes = await _channel.invokeMethod<Uint8List>('snapshot', {'id': id});
        if (!live) return;
        if (bytes == null || bytes.isEmpty || bytes.length > 8 * 1024 * 1024) {
          throw StateError('Invalid capture image');
        }
        result.complete((jpeg: base64Encode(bytes), info: info));
        return;
      }
      final request = this.request;
      if (request == null) throw StateError('Static document cannot request data');
      final packet = jsonDecode(data);
      if (packet is! List ||
          packet.length != 5 ||
          ++calls > 8 ||
          packet[0] != calls ||
          !const ['GET', 'POST'].contains(packet[1]) ||
          packet[2] is! String ||
          !packet[2].startsWith('/api/') ||
          packet[2].length > 2048 ||
          (packet[3] != null && packet[3] is! String) ||
          !const [null, 'text/plain', 'application/json'].contains(packet[4])) {
        throw const FormatException('Invalid capture request');
      }
      pending = true;
      final reply = await request(data);
      if (!live) return;
      final bytes = utf8.encode(reply);
      if (bytes.length > 1024 * 1024) throw const FormatException('Capture reply too large');
      pending = false;
      await _channel.invokeMethod<void>('reply', {'id': id, 'data': base64Encode(bytes)});
    } catch (e) {
      fail(e);
    }
  }

  Future<void> close() async {
    closed = true;
    if (!started) return;
    _channel.setMethodCallHandler(null);
    await _channel.invokeMethod<void>('stop', {'id': id}).timeout(const Duration(seconds: 2));
  }
}
