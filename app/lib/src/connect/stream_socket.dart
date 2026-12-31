part of 'read_client.dart';

WebSocketChannelException _socketError([String message = 'Connect socket failed']) =>
    WebSocketChannelException(message);

// Match raw origin-form bytes: no URL normalization, decoding, or credentials.
bool _allowedSocket(String path) {
  if (path.length > 256) return false;
  if (path == '/api/events' || path == '/api/events?sparse=true' || path == '/ws') return true;
  if (!path.startsWith('/ws?')) return false;
  final allowed = {'compact_runs=true', 'paged_items=true', 'lazy_tools=true', 'bounded_items=true'};
  return path.substring(4).split('&').every(allowed.remove);
}

final class _StreamSocket extends StreamChannelMixin<dynamic> implements WebSocketChannel, WebSocketSink {
  _StreamSocket(this._client, this._id) {
    _incoming.onCancel = () => _end(cancel: true);
    // A caller may observe only the stream, or cancel during the handshake.
    ready.ignore();
  }

  final ConnectReadClient _client;
  final int _id;
  final _incoming = StreamController<String>();
  final _ready = Completer<void>();
  final _done = Completer<void>();
  bool _opened = false;
  bool _discardPending = false;
  int _queued = 0;
  int _pending = 0;

  @override
  String? get protocol => null;
  @override
  String? get closeReason => null;
  @override
  int? get closeCode => null;
  @override
  Future<void> get ready => _ready.future;
  @override
  Future<void> get done => _done.future;
  @override
  WebSocketSink get sink => this;
  @override
  Stream<String> get stream => _incoming.stream.map((value) {
    _queued--;
    return value;
  });

  void _receive(ConnectStreamFrame frame) {
    final payload = frame.payload;
    try {
      if (!_opened || payload.length > connectStreamMaxPayload) throw _socketError();
      switch (frame.kind) {
        case ConnectStreamKind.response:
          if (_ready.isCompleted) throw _socketError();
          final fields = jsonDecode(utf8.decode(payload));
          if (fields is! Map || fields.length != 1 || fields['status'] is! int || fields['status'] != 101) {
            throw _socketError();
          }
          _ready.complete();
        case ConnectStreamKind.text:
          if (!_ready.isCompleted || _queued >= _maxChunks) throw _socketError();
          _queued++;
          _incoming.add(utf8.decode(payload));
        case ConnectStreamKind.finish:
          if (!_ready.isCompleted || payload.isNotEmpty) throw _socketError();
          _end();
        case ConnectStreamKind.failure:
          _end(error: _socketError());
        default:
          throw _socketError();
      }
    } catch (_) {
      _end(error: _socketError(), cancel: true);
    }
  }

  @override
  void add(dynamic data) {
    if (_done.isCompleted || !_ready.isCompleted) throw _socketError();
    if (data is! String) throw _socketError('Connect requires text');
    if (_pending >= _maxChunks || _client._writes >= _maxChannels * 2) {
      throw _socketError('Connect send buffer full');
    }
    final bytes = data.length <= connectStreamMaxPayload ? utf8.encode(data) : null;
    if (bytes == null || bytes.length > connectStreamMaxPayload) {
      throw _socketError('Connect text exceeds 65536 UTF-8 bytes');
    }
    _pending++;
    _client._write(
      ConnectStreamFrame(kind: ConnectStreamKind.text, id: _id, payload: bytes),
      sender: this,
    );
  }

  @override
  Future<void> addStream(Stream<dynamic> stream) async {
    await for (final value in stream) {
      add(value);
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) => _end(error: _socketError(), cancel: true);

  @override
  Future<void> close([int? closeCode, String? closeReason]) {
    _end(cancel: true, flush: true);
    return done;
  }

  void _end({WebSocketChannelException? error, bool cancel = false, bool flush = false}) {
    if (_client._sockets.remove(_id) == null) return;
    // Graceful sink close preserves accepted writes; subscription cancellation aborts them.
    _discardPending = !flush;
    if (cancel && _opened) {
      _client._write(ConnectStreamFrame(kind: ConnectStreamKind.cancel, id: _id, payload: Uint8List(0)));
    }
    if (!_ready.isCompleted) _ready.completeError(error ?? _socketError());
    if (error != null) _incoming.addError(error);
    unawaited(_incoming.close());
    _done.complete();
  }
}
