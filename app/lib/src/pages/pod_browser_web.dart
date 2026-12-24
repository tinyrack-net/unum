import 'capture_renderer.dart' show interactiveFileShell;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../core_client.dart';
import '../queries.dart';

@JS('unumMountPod')
external JSFunction _mount(
  web.HTMLIFrameElement frame,
  JSString bundle,
  JSFunction invoke,
  JSFunction stopped,
);

class PodBrowser extends StatefulWidget {
  const PodBrowser({required this.queries, required this.pod, required this.onFailure, super.key});
  final SessionQueries queries;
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
      final allowed = await widget.queries.checkPodBrowserAccess(widget.pod);
      if (!allowed) {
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
    final result = await widget.queries.api.podHttp(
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
      final bundle = await widget.queries.api.podBundle(widget.pod);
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

class StaticHtmlSurface extends StatefulWidget {
  const StaticHtmlSurface({
    required this.document,
    required this.fallback,
    this.thumbnail = false,
    this.interactive = false,
    this.pointerEnabled = true,
    bool model = false,
    required this.dark,
    super.key,
  });
  final String document;
  final Widget fallback;
  final bool thumbnail, dark, interactive, pointerEnabled;

  @override
  State<StaticHtmlSurface> createState() => _StaticHtmlSurfaceState();
}

class _StaticHtmlSurfaceState extends State<StaticHtmlSurface> {
  web.HTMLIFrameElement? _frame;

  void _syncPointerEvents() {
    _frame?.style.pointerEvents = widget.thumbnail || !widget.pointerEnabled ? 'none' : 'auto';
  }

  @override
  void didUpdateWidget(StaticHtmlSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPointerEvents();
  }

  @override
  Widget build(BuildContext context) {
    final StaticHtmlSurface(:document, :interactive, :dark, :thumbnail) = widget;
    final scheme = dark ? 'dark' : 'light';
    return HtmlElementView.fromTagName(
      key: ValueKey((document, interactive ? null : scheme, thumbnail, interactive)),
      tagName: 'iframe',
      onElementCreated: (element) {
        final frame = element as web.HTMLIFrameElement;
        frame.setAttribute('sandbox', interactive && !thumbnail ? 'allow-scripts' : '');
        frame.referrerPolicy = 'no-referrer';
        frame.style.border = '0';
        frame.style.setProperty('color-scheme', scheme);
        _frame = frame;
        _syncPointerEvents();
        if (thumbnail) {
          frame.setAttribute('inert', '');
          frame.setAttribute('scrolling', 'no');
        }
        frame.srcdoc =
            (interactive && !thumbnail ? interactiveFileShell(document, dark: dark, native: false) : document)
                .toJS;
      },
    );
  }
}
