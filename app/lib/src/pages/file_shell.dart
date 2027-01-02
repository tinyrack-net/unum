import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;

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
    interactive: true,
    native: native,
    payload: payload,
  );
}

String staticFileShell(
  String document, {
  required bool dark,
  FilePayload? payload,
}) {
  return _fileShell(document, dark: dark, payload: payload);
}

String _fileShell(
  String document, {
  required bool dark,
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
      : "channel.postMessage('ready');"}
};
document.body.append(frame);
}
$launch
</script></body></html>''';
}
