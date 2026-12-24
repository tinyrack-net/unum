import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show Factory, kDebugMode;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'capture_renderer.dart';
import '../core_client.dart';
import '../queries.dart';

const _type = 'net.tinyrack.unum/capsule';
const _desktop = MethodChannel('$_type-desktop');

Future<bool> podBrowserAvailable() async {
  if (Platform.isLinux) {
    try {
      return await _desktop.invokeMethod<bool>('supported') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
  return Platform.isAndroid || Platform.isWindows || Platform.isMacOS;
}

// The native surface hosts the same trusted bootstrap as the web app. Capsule
// bytes travel as base64 *data*; only the opaque child executes their JS.
String podShell(String host, PodBundle bundle, {bool internet = false}) {
  final data = base64Encode(
    utf8.encode(
      jsonEncode({
        'html': bundle.html,
        'css': bundle.css,
        'js': bundle.js,
        'assets': bundle.assets,
        'internet': internet,
      }),
    ),
  );
  final script = host.replaceAll('</script>', r'<\/script>');
  return '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src about:; img-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'">
<style>body{margin:0}iframe{display:block;width:100vw;height:100vh;border:none}</style></head>
<body><script>$script</script><script>
(() => {
  const decode = s => new TextDecoder().decode(Uint8Array.from(atob(s), c=>c.charCodeAt(0)));
  const channel = window.UnumCapsule || window.chrome?.webview || window.webkit?.messageHandlers?.UnumCapsule;
  let pending;
  window.unumCapsuleReply = data => {
    const resolve = pending;
    pending = null;
    if (resolve) resolve(decode(data));
  };
  window.chrome?.webview?.addEventListener('message', e=>window.unumCapsuleReply(e.data));
  const send = data => new Promise(resolve=>{pending=resolve;channel.postMessage(data)});
  const frame = document.createElement('iframe');
  const stop = () => channel.postMessage('stopped');
  window.unumMountPod(frame, decode('$data'), send, stop);
  document.body.append(frame);
  channel.postMessage('ready');
})();
</script></body></html>''';
}

/// Static by default. Only the detail viewer may opt into a sandboxed script session.
class StaticHtmlSurface extends StatefulWidget {
  const StaticHtmlSurface({
    required this.document,
    required this.fallback,
    this.thumbnail = false,
    this.interactive = false,
    this.pointerEnabled = true,
    this.model = false,
    required this.dark,
    super.key,
  });
  final String document;
  final Widget fallback;
  final bool thumbnail, dark, interactive, pointerEnabled, model;

  @override
  State<StaticHtmlSurface> createState() => _StaticHtmlSurfaceState();
}

class _StaticHtmlSurfaceState extends _NativeSurfaceState<StaticHtmlSurface> {
  @override
  Future<String?> _load() async {
    if (widget.thumbnail && _overlay) {
      final bytes = await _capture.staticThumbnail(widget.document, dark: widget.dark);
      if (_active) _image = bytes;
      return null;
    }
    if (!await podBrowserAvailable() || !_active) return null;
    if (widget.interactive && !widget.thumbnail) {
      return interactiveFileShell(widget.document, dark: widget.dark, native: true, payload: _payload);
    }
    return staticFileShell(
      widget.document,
      dark: widget.dark,
      thumbnail: widget.thumbnail,
      payload: _payload,
    );
  }

  @override
  void _failed() => setState(() {});

  final _capture = CaptureRenderer();
  Uint8List? _image;

  @override
  void dispose() {
    _capture.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_image case final bytes?) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        errorBuilder: (_, _, _) => widget.fallback,
      );
    }
    return _active && !(widget.thumbnail && _overlay) ? super.build(context) : widget.fallback;
  }
}

class PodBrowser extends StatefulWidget {
  const PodBrowser({required this.queries, required this.pod, required this.onFailure, super.key});
  final SessionQueries queries;
  final PodSummary pod;
  final VoidCallback onFailure;
  @override
  State<PodBrowser> createState() => _PodBrowserState();
}

class _PodBrowserState extends _NativeSurfaceState<PodBrowser> {
  Timer? _watch;
  bool _busy = false, _checking = false;
  int _generation = 0, _sequence = 0;
  final _window = Stopwatch()..start();
  int _calls = 0;

  @override
  Future<String?> _load() async {
    final pod = widget.pod;
    if (!pod.canRunBrowser) return null;
    final bundle = await widget.queries.api.podBundle(pod);
    final host = await rootBundle.loadString('web/pod_host.js');
    if (!_active) return null;
    _generation = bundle.generation;
    return podShell(host, bundle, internet: pod.internet);
  }

  @override
  void _failed() => widget.onFailure();

  @override
  void _ready() {
    _watch = Timer.periodic(const Duration(seconds: 15), (_) => _check());
  }

  @override
  void _shutdown() {
    _watch?.cancel();
    super._shutdown();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _watch != null) unawaited(_check());
  }

  Future<void> _check() async {
    if (!_active || _checking) return;
    _checking = true;
    try {
      final allowed = await widget.queries.checkPodBrowserAccess(widget.pod);
      if (!allowed) {
        _stop();
      }
    } catch (e) {
      _failure(e);
    } finally {
      _checking = false;
    }
  }

  @override
  Future<void> _message(String data) async {
    if (_window.elapsed.inSeconds >= 10) {
      _window.reset();
      _calls = 0;
    }
    if (_watch == null || _busy || ++_calls > 60) return _stop();
    _busy = true;
    final packet = jsonDecode(data);
    if (packet is! List || packet.length != 5 || packet.first != ++_sequence) return _stop();
    final path = packet[2] as String;
    final method = packet[1] as String;
    final external =
        widget.pod.internet &&
        path.startsWith('https://') &&
        method == 'GET' &&
        packet[3] == null &&
        packet[4] == null;
    if ((!external && !path.startsWith('/api/')) || path.length > 2048 || !{'GET', 'POST'}.contains(method)) {
      return _stop();
    }
    final pod = widget.pod;
    final result = await widget.queries.api
        .podHttp(
          pod.id,
          revision: pod.revision,
          generation: _generation,
          browser: true,
          request: PodRequest(
            method: method,
            path: path,
            body: packet[3] as String?,
            contentType: packet[4] as String?,
          ),
        )
        .timeout(const Duration(seconds: 20));
    if (!_active || result.revision != pod.revision) return _stop();
    _generation = result.generation;
    final r = result.response;
    final payload = base64Encode(utf8.encode(jsonEncode([r.status, r.contentType, r.body])));
    _busy = false;
    await _channel!.invokeMethod<void>('reply', _overlay ? {'id': _id, 'data': payload} : payload);
  }
}

// Share platform lifecycle and exclusive overlay ownership, not capsule access.
abstract class _NativeSurfaceState<T extends StatefulWidget> extends State<T> with WidgetsBindingObserver {
  static int _next = 0;
  static String? _owner;
  final _id = 'view-${++_next}';
  final _surface = GlobalKey();
  bool get _overlay => Platform.isWindows || Platform.isLinux;
  MethodChannel? _channel;
  Timer? _startup;
  late final _payload =
      Platform.isAndroid && widget is StaticHtmlSurface && (widget as StaticHtmlSurface).model
      ? FilePayload(android: true)
      : windowsFilePayload();
  bool _active = true;
  String? _html;
  Rect? _rect;

  Future<String?> _load();
  void _failed();
  void _ready() {}
  Future<void> _message(String data) async => _stop();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startup = Timer(const Duration(seconds: 25), _stop);
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      final html = await _load();
      if (!_active) return;
      if (html == null) return _stop();
      setState(() => _html = html);
      if (_overlay) _layout();
    } catch (e) {
      _failure(e);
    }
  }

  void _failure(Object e) {
    if (kDebugMode) {
      debugPrint(
        'Native surface failure: ${e.runtimeType} ${e is ApiException
            ? e.status
            : e is PlatformException
            ? e.code
            : ""}',
      );
    }
    _stop();
  }

  void _stop() {
    if (!_active) return;
    _shutdown();
    if (mounted) _failed();
  }

  void _shutdown() {
    if (!_active) return;
    _active = false;
    _startup?.cancel();
    final channel = _channel;
    if (channel != null) {
      if (!_overlay || _owner == _id) {
        channel.setMethodCallHandler(null);
        if (_overlay) _owner = null;
      }
      unawaited(channel.invokeMethod<void>('close', _overlay ? {'id': _id} : null).catchError((Object _) {}));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _shutdown();
    super.dispose();
  }

  Future<void> _receive(MethodCall call) async {
    if (!_active) return;
    try {
      dynamic data = call.arguments;
      if (_overlay) {
        if (data is! Map || data['id'] != _id) return;
        data = data['data'];
      }
      if (call.method != 'message' || data is! String || data.length > 70000) return _stop();
      if (_startup != null) {
        if (_payload?.pending == true) {
          if (data != 'file-part') return _stop();
          // A large preview may take longer than the startup timeout to
          // transfer. Only a valid request advancing the finite payload
          // renews the idle deadline; the final part still requires ready.
          _startup!.cancel();
          _startup = Timer(const Duration(seconds: 25), _stop);
          final part = _payload!.next();
          await _channel!.invokeMethod<void>('reply', _overlay ? {'id': _id, 'data': part} : part);
          return;
        }
        if (data != 'ready') return _stop();
        _startup!.cancel();
        _startup = null;
        _ready();
        return;
      }
      await _message(data);
    } catch (e) {
      _failure(e);
    }
  }

  Future<void> _start(MethodChannel channel, [Map<String, Object>? args]) async {
    if (!_active) return;
    if (_overlay) {
      if (_owner != null) return _stop();
      _owner = _id;
    }
    _channel = channel;
    channel.setMethodCallHandler(_receive);
    try {
      await channel.invokeMethod<void>('start', args);
    } catch (e) {
      _failure(e);
    }
  }

  @override
  void didChangeMetrics() {
    if (_overlay) _layout();
  }

  void _layout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_active || _html == null) return;
      final box = _surface.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || box.size.isEmpty) return;
      final ratio = View.of(context).devicePixelRatio;
      final rect = (box.localToGlobal(Offset.zero) * ratio) & (box.size * ratio);
      if (rect == _rect) return;
      _rect = rect;
      final args = {
        'id': _id,
        'x': rect.left.round(),
        'y': rect.top.round(),
        'width': rect.width.round(),
        'height': rect.height.round(),
      };
      if (_channel == null) {
        unawaited(_start(_desktop, {...args, 'html': _html!}));
      } else {
        unawaited(_desktop.invokeMethod<void>('bounds', args).catchError((Object _) => _stop()));
      }
    });
  }

  void _created(int id) => unawaited(_start(MethodChannel('$_type/$id')));
  @override
  Widget build(BuildContext context) {
    if (_html == null) return const SizedBox.expand();
    if (_overlay) {
      return LayoutBuilder(
        builder: (_, constraints) {
          _layout();
          return SizedBox.expand(key: _surface);
        },
      );
    }
    final args = {'html': _html};
    if (Platform.isAndroid) {
      return AndroidView(
        viewType: _type,
        creationParams: args,
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: _created,
        gestureRecognizers: {Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new)},
      );
    }
    if (Platform.isMacOS) {
      return AppKitView(
        viewType: _type,
        creationParams: args,
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: _created,
      );
    }
    return const SizedBox.shrink();
  }
}
