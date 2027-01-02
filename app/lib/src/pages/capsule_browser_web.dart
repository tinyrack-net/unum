import 'capture_renderer.dart' show interactiveFileShell;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../core_client.dart';
import '../queries.dart';
import 'capsule_refresh.dart';
import 'capsule_bridge.dart';

@JS('unumMountCapsule')
external _Mounted _mount(
  web.HTMLIFrameElement frame,
  JSString bundle,
  JSFunction invoke,
  JSFunction stopped,
  JSAny? captureReady,
  JSAny? inspect,
  _Hooks hooks,
);

extension type _Hooks._(JSObject _) implements JSObject {
  external factory _Hooks({JSFunction loaded, JSFunction refresh});
}

extension type _Mounted(JSFunction close) implements JSFunction {
  external void refreshed(JSString status);
}

class CapsuleBrowser extends StatefulWidget {
  const CapsuleBrowser({
    required this.queries,
    required this.card,
    this.covered = false,
    required this.onFailure,
    this.refresh,
    this.onLoaded,
    super.key,
  });
  final CapsuleRefresh? refresh;
  final VoidCallback? onLoaded;
  final SessionQueries queries;
  final CapsuleSummary card;
  final bool covered;
  final VoidCallback onFailure;
  @override
  State<CapsuleBrowser> createState() => _CapsuleBrowserState();
}

class _CapsuleBrowserState extends State<CapsuleBrowser> {
  _Mounted? _view;
  web.HTMLIFrameElement? _frame;

  @override
  void didUpdateWidget(CapsuleBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.covered != widget.covered) _frame?.inert = widget.covered;
  }

  Timer? _timer;
  late final _bridge = CapsuleBridge(queries: widget.queries, card: widget.card, refresh: widget.refresh);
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
    _bridge.shutdown();
    widget.refresh?.pageStatus.removeListener(_announce);
    _view?.callAsFunction();
    _view = null;
  }

  void _announce() {
    final status = widget.refresh?.pageStatus.value;
    if (_active && status != null) _view?.refreshed(CapsuleBridge.pageJson(status).toJS);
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
      if (!await _bridge.allowed()) {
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
    final reply = await _bridge.request(jsonDecode(data.toDart));
    if (!_active) throw StateError('Closed capsule');
    return jsonEncode(reply).toJS;
  }

  Future<JSString> _refresh() async {
    if (!_active || !mounted) throw StateError('Closed capsule');
    return (await _bridge.requestRefresh()).toJS;
  }

  Future<void> _start(Object element) async {
    final frame = element as web.HTMLIFrameElement;
    frame.style.border = '0';
    _frame = frame;
    frame.inert = widget.covered;
    frame.title = widget.card.title;
    try {
      if (!widget.card.canRunBrowser) return _fail();
      final bundle = await widget.queries.api.capsuleBundle(widget.card);
      if (!_active || !mounted) return;
      _view = _mount(
        frame,
        jsonEncode({
          'html': bundle.html,
          'css': bundle.css,
          'js': bundle.js,
          'assets': bundle.assets,
          'internet': widget.card.internet,
        }).toJS,
        ((JSString data) => _invoke(data).toJS).toJS,
        _fail.toJS,
        null,
        null,
        _Hooks(loaded: (() => widget.onLoaded?.call()).toJS, refresh: (() => _refresh().toJS).toJS),
      );
      widget.refresh?.pageStatus.addListener(_announce);
      _announce();
      _timer = Timer.periodic(const Duration(seconds: 15), (_) => _check());
    } catch (_) {
      _fail();
    }
  }

  @override
  Widget build(BuildContext context) =>
      HtmlElementView.fromTagName(tagName: 'iframe', onElementCreated: _start);
}

Future<bool> capsuleBrowserAvailable() async => true;

class StaticHtmlSurface extends StatelessWidget {
  const StaticHtmlSurface({
    required this.document,
    required this.fallback,
    this.thumbnail = false,
    this.interactive = false,
    bool model = false,
    required this.dark,
    super.key,
  });
  final String document;
  final Widget fallback;
  final bool thumbnail, dark, interactive;

  @override
  Widget build(BuildContext context) {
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
        if (thumbnail) {
          frame.style.pointerEvents = 'none';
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
