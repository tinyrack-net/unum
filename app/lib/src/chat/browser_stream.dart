import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core_client.dart' show BrowserDialog, BrowserDialogKind, browserOrigin;

enum BrowserLink { connecting, live, elsewhere, failed, ended }

class BrowserFrame {
  const BrowserFrame(this.jpeg, this.width, this.height);
  final Uint8List jpeg;
  final int width, height;
}

/// Where the page is and what has focus. Mirrors `StreamEvent::Page`.
class BrowserPageState {
  const BrowserPageState({
    required this.origin,
    this.editable = false,
    this.multiline = false,
    this.private = false,
    this.cursor = 'default',
    this.field,
  });
  final String origin, cursor;
  final bool editable, multiline, private;

  /// Top and bottom of the focused field as fractions of the page.
  final (double, double)? field;
}

/// Sealed frames in, sealed input out, over one socket that reconnects with a
/// fresh key. Input made while disconnected is dropped, never replayed late.
class BrowserStream {
  BrowserStream({
    this.direct = false,
    this.onNavigationFailed,
    this.onPopup,
    this.onServiceWorkers,
    required this.serverKey,
    required this.connect,
    required this.onLink,
    required this.onFrame,
    required this.onPage,
    required this.onDialog,
    required this.onRefused,
    required this.origin,
  }) : onProtected = null;

  BrowserStream.observer({
    required this.connect,
    required this.onLink,
    required this.onFrame,
    required void Function() protected,
  }) : onProtected = protected,
       direct = false,
       onNavigationFailed = null,
       onPopup = null,
       onServiceWorkers = null,
       serverKey = const [],
       origin = '',
       onDialog = null,
       onPage = _ignorePage,
       onRefused = _ignoreRefusal;
  static void _ignorePage(BrowserPageState _) {}
  static void _ignoreRefusal() {}
  final void Function()? onProtected;
  bool get _observer => onProtected != null;
  void watch() {
    if (_observer) unawaited(_run());
  }

  Future<void>? _running;
  Future<void> _run() => _running = _open();

  final bool direct;
  final void Function()? onNavigationFailed;
  final void Function(String?, String)? onPopup;
  final void Function(bool)? onServiceWorkers;
  final List<int> serverKey;
  final WebSocketChannel? Function() connect;
  final void Function(BrowserLink) onLink;
  final void Function(BrowserFrame) onFrame;
  final void Function(BrowserPageState) onPage;
  final void Function() onRefused;
  final void Function(BrowserDialog?, String)? onDialog;
  BrowserDialog? _dialog;
  bool _answered = false;

  /// Match by instance, not just ID: stale controls cannot answer on a new connection.
  void answer(BrowserDialog dialog, bool accept, String text) {
    if (_observer || !_live || _answered || dialog != _dialog) return;
    _answered = true;
    _socket!.sink.add(
      _seal('dialog', {
        'origin': dialog.origin,
        'id': dialog.id,
        'accept': accept,
        'text': accept && dialog.kind == BrowserDialogKind.prompt ? text : null,
      }),
    );
  }

  /// The site shown now. The server drops input meant for another one.
  String origin;
  WebSocketChannel? _socket;
  nacl.Box? _box;
  Timer? _retry;
  Map<String, Object>? _size;
  int _seq = 0, _failures = 0, _attempt = 0;
  bool _closed = false, _live = false;

  /// The first size opens the connection.
  void resize(int width, int height, double scale, {required bool touch}) {
    if (_observer) return;
    final first = _size == null;
    _size = {'width': width, 'height': height, 'scale': scale, 'touch': touch};
    if (first) {
      unawaited(_run());
    } else {
      send('resize', _size!);
    }
  }

  void send(String type, [Map<String, Object> fields = const {}]) {
    if (_observer && (type != 'ack' || fields.isNotEmpty)) return;
    if (type == 'dialog' || (_dialog != null && type != 'ack' && type != 'resize')) return;
    if (_live) _socket?.sink.add(_seal(type, fields));
  }

  void retry() {
    _failures = 0;
    unawaited(_run());
  }

  /// Completes once the peer has closed too, when the transport reports it.
  Future<void> close() {
    _closed = true;
    _dialog = null;
    _live = false;
    _retry?.cancel();
    unawaited(_socket?.sink.close());
    return _running ?? Future.value();
  }

  Uint8List _seal(String type, Map<String, Object?> fields) => Uint8List.fromList(
    _box!.encrypt(utf8.encode(jsonEncode({'seq': ++_seq, 'origin': origin, 'type': type, ...fields}))),
  );

  Future<void> _open() async {
    if (_closed) return;
    _retry?.cancel();
    final attempt = ++_attempt;
    _dialog = null;
    _live = false;
    unawaited(_socket?.sink.close());
    onLink(BrowserLink.connecting);
    final key = nacl.PrivateKey.generate();
    _box = null;
    _seq = 0;
    WebSocketChannel? socket;
    try {
      socket = _socket = connect();
      if (socket == null) {
        onLink(BrowserLink.failed);
        return;
      }
      await socket.ready.timeout(const Duration(seconds: 10));
      if (_closed || attempt != _attempt) return;
      final messages = StreamIterator(socket.stream);
      try {
        var peer = serverKey;
        if (_observer || direct) {
          if (!await messages.moveNext().timeout(Duration(seconds: direct ? 25 : 10))) {
            throw StateError('closed');
          }
          if (_closed || attempt != _attempt) return;
          peer = messages.current as List<int>;
        }
        _box = nacl.Box(myPrivateKey: key, theirPublicKey: nacl.PublicKey(Uint8List.fromList(peer)));
        socket.sink.add(
          Uint8List.fromList([
            ...key.publicKey,
            ...(_observer ? _seal('watch', const {}) : _seal('resize', _size!)),
          ]),
        );
        _live = true;
        var first = true;
        while (await (direct && first
            ? messages.moveNext().timeout(const Duration(seconds: 15))
            : messages.moveNext())) {
          first = false;
          if (attempt != _attempt) return;
          // Keep reading until the peer closes; discard what still arrives.
          if (_closed) continue;
          _receive(messages.current as List<int>);
        }
      } finally {
        unawaited(messages.cancel());
      }
    } catch (_) {
      // Transport errors can contain the authenticated URL. Never surface it.
    }
    if (_closed || attempt != _attempt) return;
    _live = false;
    _dialog = null;
    unawaited(socket?.sink.close());
    switch (socket?.closeCode) {
      case 4000 || 4001:
        onLink(BrowserLink.ended);
      case 4002:
        onLink(BrowserLink.elsewhere);
      default:
        if (direct || ++_failures > 6) {
          onLink(BrowserLink.failed);
        } else {
          onLink(BrowserLink.connecting);
          _retry = Timer(Duration(milliseconds: 300 * _failures), _run);
        }
    }
  }

  void _receive(List<int> data) {
    final sealed = data is Uint8List ? data : Uint8List.fromList(data);
    final plain = Uint8List.fromList(_box!.decrypt(nacl.EncryptedMessage.fromList(sealed)));
    final head = ByteData.sublistView(plain).getUint32(0);
    final event = jsonDecode(utf8.decode(Uint8List.sublistView(plain, 4, 4 + head))) as Map<String, dynamic>;
    switch (event['type']) {
      case 'dialog':
        if (_observer) return;
        final data = event['dialog'] as Map<String, dynamic>?;
        final next = data == null ? null : BrowserDialog.fromJson(data);
        if (next?.id == _dialog?.id) return;
        _dialog = next;
        _answered = false;
        // A modal can block the first frame. Do not start sign-in navigation.
        final message = event['message'] as String;
        final bounded = String.fromCharCodes(message.runes.take(2048));
        onDialog!(next, bounded.length < message.length ? '$bounded…' : bounded);
      case 'frame':
        _failures = 0;
        onLink(BrowserLink.live);
        onFrame(
          BrowserFrame(Uint8List.sublistView(plain, 4 + head), event['width'] as int, event['height'] as int),
        );
      case 'protected':
        if (!_observer) throw const FormatException();
        _failures = 0;
        onLink(BrowserLink.live);
        onProtected!();
      case 'page':
        final field = event['field'] as List?;
        origin = browserOrigin(event['origin']);
        // A blank page may never produce a frame. It can still accept navigation.
        if (!_observer && !direct) onLink(BrowserLink.live);
        onPage(
          BrowserPageState(
            origin: origin,
            editable: event['editable'] as bool,
            multiline: event['multiline'] as bool,
            private: event['private'] as bool,
            cursor: event['cursor'] as String,
            field: field == null ? null : ((field[0] as num).toDouble(), (field[1] as num).toDouble()),
          ),
        );
      case 'service_workers':
        if (direct) onServiceWorkers?.call(event['enabled'] as bool);
      case 'popup':
        if (!_observer) onPopup?.call(event['id'], browserOrigin(event['origin']));
      case 'navigation_failed':
        onNavigationFailed?.call();
      case 'return_refused':
        onRefused();
    }
  }
}
