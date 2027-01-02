import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;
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
    for (final name in ['capsule_host', 'capsule_action', 'capsule_layout', 'capture_renderer'])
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

// WebView2 NavigateToString has a 2 MiB limit. Leave only the trusted
// shell in the navigation and send file data to that top-level view in
// bounded replies. The sandboxed child has no channel to request more data.
class FilePayload {
  FilePayload({this.android = false});
  final bool android;

  // Only the trusted model template uses this transport. Keep the large
  // base64 block out of srcdoc, Android platform creation and HTML parsing.
  String androidModel(String document) {
    const marker = 'type="application/octet-stream">';
    final markerAt = document.indexOf(marker);
    if (markerAt < 0) throw const FormatException();
    final start = markerAt + marker.length;
    final end = document.indexOf('</script>', start);
    if (end <= start) throw const FormatException();
    final source = document.substring(start, end);
    _data = source;
    final template = document.replaceRange(start, end, '');
    final length =
        source.length ~/ 4 * 3 -
        (source.endsWith('==')
            ? 2
            : source.endsWith('=')
            ? 1
            : 0);
    return """
const model = new Uint8Array($length);
let offset = 0;
function receiveModel(frame, channel) {
  window.unumCapsuleReply = encoded => {
    const raw = atob(encoded);
    for (let i = 0; i < raw.length; ++i) model[offset++] = raw.charCodeAt(i);
    if (offset < model.length) return channel.postMessage('file-part');
    delete window.unumCapsuleReply;
    if (offset !== model.length || !frame.isConnected) return;
    frame.contentWindow.postMessage(model.buffer, '*', [model.buffer]);
    channel.postMessage('ready');
  };
  channel.postMessage('file-part');
}
mount('${base64Encode(utf8.encode(template))}');""";
  }

  String? _data;
  int _offset = 0;
  bool get pending => _data != null;
  String encode(String data) {
    if (data.length < 900 * 1024) return "mount('$data');";
    _data = data;
    return """
const parts = [];
const receive = event => {
  parts.push(event.data);
  if (parts.length === ${(data.length + chunk - 1) ~/ chunk}) {
    window.chrome.webview.removeEventListener('message', receive);
    mount(parts.join(''));
    parts.length = 0;
  } else window.chrome.webview.postMessage('file-part');
};
window.chrome.webview.addEventListener('message', receive);
window.chrome.webview.postMessage('file-part');""";
  }

  static const chunk = 512 * 1024;
  String next() {
    final data = _data!;
    final end = (_offset + chunk).clamp(0, data.length);
    final part = data.substring(_offset, end);
    _offset = end;
    if (end == data.length) _data = null;
    return part;
  }
}

FilePayload? windowsFilePayload() =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows ? FilePayload() : null;

// Only the trusted shell can reach the native readiness channel. On web the
// shell is itself sandboxed, with frame-src limiting its child's navigation.
String interactiveFileShell(String source, {required bool dark, required bool native, FilePayload? payload}) {
  const prelude = """<!doctype html><meta charset="utf-8"><base href="about:srcdoc">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; worker-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
<meta name="referrer" content="no-referrer"><meta http-equiv="x-dns-prefetch-control" content="off">
<script>
for (const name of ['RTCPeerConnection','webkitRTCPeerConnection','RTCIceTransport']) {
  try { Object.defineProperty(window, name, {value: undefined, configurable: false}); } catch (_) {}
}
</script>""";
  return _fileShell(
    prelude + source,
    dark: dark,
    thumbnail: false,
    interactive: true,
    native: native,
    payload: payload,
  );
}

String staticFileShell(
  String document, {
  required bool dark,
  required bool thumbnail,
  bool snapshot = false,
  FilePayload? payload,
}) {
  return _fileShell(document, dark: dark, thumbnail: thumbnail, snapshot: snapshot, payload: payload);
}

String _fileShell(
  String document, {
  required bool dark,
  required bool thumbnail,
  bool snapshot = false,
  bool interactive = false,
  bool native = true,
  FilePayload? payload,
}) {
  // Only the trusted parent signals readiness. Never install capsule_host, a
  // message listener, or a reply path. File bytes are data, not shell markup.
  final String launch;
  final modelTransfer = payload?.android == true;
  if (modelTransfer) {
    launch = payload!.androidModel(document);
  } else {
    final data = base64Encode(utf8.encode(document));
    launch = payload?.encode(data) ?? "mount('$data');";
  }
  return '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src about:; img-src data:; font-src data:; form-action 'none'; base-uri about:">
<style>html{color-scheme:${dark ? 'dark' : 'light'};background:Canvas}body{margin:0}iframe{display:block;width:100vw;height:100vh;border:none}</style></head>
<body><script>
function mount(encoded) {
const frame = document.createElement('iframe');
frame.setAttribute('sandbox', '${interactive ? 'allow-scripts' : ''}');
frame.allow = "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; display-capture 'none'; fullscreen 'none'; payment 'none'; usb 'none'; serial 'none'";
frame.style.colorScheme = '${dark ? 'dark' : 'light'}';
frame.referrerPolicy = 'no-referrer';
if ($thumbnail) frame.setAttribute('inert','');
const bytes = new Uint8Array(Math.floor(encoded.length / 4) * 3);
let length = 0;
for (let i = 0; i < encoded.length; i += 65536) {
  const block = atob(encoded.slice(i, i + 65536));
  for (let j = 0; j < block.length; j++) bytes[length++] = block.charCodeAt(j);
}
frame.srcdoc = new TextDecoder().decode(bytes.subarray(0, length));
let loaded = false;
frame.onload = () => {
  if (loaded) { frame.remove(); return; }
  loaded = true;
  if (!$native) return;
  const channel = window.UnumCapsule || window.chrome?.webview || window.webkit?.messageHandlers?.UnumCapsule;
  ${modelTransfer
      ? 'receiveModel(frame, channel);'
      : snapshot
      ? "setTimeout(() => channel.postMessage('done:{}'), 150);"
      : "channel.postMessage('ready');"}
};
document.body.append(frame);
}
$launch
</script></body></html>''';
}

typedef _Shot = ({String jpeg, Map<String, dynamic> info});

class CaptureRenderer {
  // One native surface and one inbound MethodChannel handler per isolate.
  static _Capture? _active;
  _Capture? _owned;

  // Serialize adjacent HTML cards on the shared native snapshot surface.
  static Future<void> _thumbnailTail = Future.value();
  int _generation = 0;
  static int _snapshotId = 0;
  Future<Uint8List?> staticThumbnail(String document, {required bool dark}) async {
    final previous = _thumbnailTail;
    final done = Completer<void>();
    _thumbnailTail = done.future;
    final generation = _generation;
    try {
      await previous;
      if (generation != _generation || _active != null) return null;
      if (!await captureSupported() || generation != _generation || _active != null) return null;
      final payload = windowsFilePayload();
      final shot = await _run(
        _Capture('file-${++_snapshotId}', null, dark, payload),
        Future.value(
          staticFileShell(document, dark: dark, thumbnail: true, snapshot: true, payload: payload),
        ),
        512,
        512,
      );
      return base64Decode(shot.jpeg);
    } finally {
      done.complete();
    }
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

  void cancel() {
    _generation++;
    _owned?.fail(StateError('Capture cancelled'));
  }
}

class _Capture {
  _Capture(this.id, this.request, this.dark, [this.payload]);
  final FilePayload? payload;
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
      if (payload?.pending == true) {
        if (data != 'file-part') throw StateError('Invalid file request');
        await _channel.invokeMethod<void>('reply', {'id': id, 'data': payload!.next()});
        return;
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
