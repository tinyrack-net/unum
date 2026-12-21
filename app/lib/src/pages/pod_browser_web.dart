import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../core_client.dart';

@JS('unumMountPod')
external JSFunction _mount(
  web.HTMLIFrameElement frame,
  JSString bundle,
  JSFunction invoke,
  JSFunction stopped,
);

class PodBrowser extends StatefulWidget {
  const PodBrowser({required this.api, required this.pod, required this.onFailure, super.key});
  final CoreApi api;
  final PodSummary pod;
  final VoidCallback onFailure;
  @override
  State<PodBrowser> createState() => _PodBrowserState();
}

class _PodBrowserState extends State<PodBrowser> {
  JSFunction? _close;
  Timer? _timer;
  int _generation = 0;
  bool _active = true;
  bool _checking = false;
  @override
  void dispose() {
    _shutdown();
    super.dispose();
  }

  void _shutdown() {
    _active = false;
    _timer?.cancel();
    _close?.callAsFunction();
    _close = null;
  }

  void _fail() {
    if (!_active || !mounted) return;
    _shutdown();
    widget.onFailure();
  }

  Future<void> _check() async {
    if (!_active || _checking) return;
    _checking = true;
    try {
      final pod = widget.pod;
      final pods = await widget.api.capsuleLibrary().timeout(const Duration(seconds: 10));
      if (!pods.any((p) => p.id == pod.id && p.revision == pod.revision && p.canRunBrowser)) {
        _fail();
      }
    } catch (_) {
      _fail();
    } finally {
      _checking = false;
    }
  }

  Future<JSString> _invoke(JSString data) async {
    if (!_active || !mounted) throw StateError('Closed capsule');
    final parts = jsonDecode(data.toDart) as List;
    final pod = widget.pod;
    final result = await widget.api.podHttp(
      pod.id,
      revision: pod.revision,
      generation: _generation,
      browser: true,
      request: PodRequest(
        method: parts[1] as String,
        path: parts[2] as String,
        body: parts[3] as String?,
        contentType: parts[4] as String?,
      ),
    );
    if (!_active || result.revision != pod.revision) throw StateError('Stale capsule');
    _generation = result.generation;
    final r = result.response;
    return jsonEncode([r.status, r.contentType, r.body]).toJS;
  }

  Future<void> _start(Object element) async {
    final frame = element as web.HTMLIFrameElement;
    frame.style.border = '0';
    frame.title = widget.pod.title;
    try {
      if (!widget.pod.canRunBrowser) return _fail();
      final bundle = await widget.api.podBundle(widget.pod);
      if (!_active || !mounted) return;
      _generation = bundle.generation;
      _close = _mount(
        frame,
        jsonEncode({
          'html': bundle.html,
          'css': bundle.css,
          'js': bundle.js,
          'assets': bundle.assets,
          'internet': widget.pod.internet,
        }).toJS,
        ((JSString data) => _invoke(data).toJS).toJS,
        _fail.toJS,
      );
      _timer = Timer.periodic(const Duration(seconds: 15), (_) => _check());
    } catch (_) {
      _fail();
    }
  }

  @override
  Widget build(BuildContext context) =>
      HtmlElementView.fromTagName(tagName: 'iframe', onElementCreated: _start);
}

Future<bool> podBrowserAvailable() async => true;
