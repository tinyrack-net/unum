import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'stream_wire.dart';

part 'attachment_transfer.dart';
part 'stream_socket.dart';

const _maxChannels = 16;
const _maxChunks = 8;
const _maxBufferedGet = 8 * 1024 * 1024;
const _uuid = r'[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}';
final _resource = RegExp('^/api/(?:files/$_uuid|attachments/$_uuid(?:/thumbnail)?)\$');
final _metadata = RegExp('^/api/(?:projects/$_uuid(?:/conversation-count)?|conversations/$_uuid/summary)\$');
final _pageField = RegExp(r'^(?:project|limit|cursor)=[A-Za-z0-9_-]*$');
final _range = RegExp(r'^bytes=([0-9]{0,20})-([0-9]{0,20})$');
final _maxU64 = BigInt.parse('18446744073709551615');

http.ClientException _error() => http.ClientException('Connect read failed');

bool _validRange(String value) {
  final match = _range.firstMatch(value);
  if (match == null) return false;
  final start = BigInt.tryParse(match[1]!);
  final end = BigInt.tryParse(match[2]!);
  if (start == null) return end != null && end > BigInt.zero && end <= _maxU64;
  return start <= _maxU64 && (end == null || (end >= start && end <= _maxU64));
}

// Mirrors connect/activation/read.rs. Never decode a path or reconstruct a query.
bool _allowed(Uri url) {
  if (url.path == '/api/conversations/page') {
    return !url.hasQuery || url.query.split('&').every(_pageField.hasMatch);
  }
  if (url.path == '/api/projects') {
    return !url.hasQuery ||
        url.query.split('&').every((f) => !f.startsWith('project=') && _pageField.hasMatch(f));
  }
  return !url.hasQuery &&
      (const {
            '/api/me',
            '/api/conversations',
            '/api/status',
            '/api/envs',
            '/api/connect/push-capability',
          }.contains(url.path) ||
          _resource.hasMatch(url.path) ||
          _metadata.hasMatch(url.path));
}

Uint8List _open(http.BaseRequest request, Uri origin) {
  final url = request.url;
  if (request is! http.Request ||
      request.finalized ||
      url.scheme != 'https' ||
      url.authority != origin.authority ||
      url.hasFragment ||
      url.toString().length > connectStreamMaxPayload) {
    throw _error();
  }
  final Map<String, Object> fields;
  final notification = url.path == '/api/connect/notifications';
  if (notification) {
    if (url.hasQuery || !const {'GET', 'PUT', 'DELETE'}.contains(request.method)) throw _error();
    final put = request.method == 'PUT';
    if (put
        ? request.headers.length != 1 ||
              request.headers['content-type'] != 'application/json' ||
              request.contentLength > 8192
        : request.headers.isNotEmpty || request.contentLength != 0) {
      throw _error();
    }
    fields = {
      'notifications': request.method.toLowerCase(),
      if (put) 'body': jsonDecode(utf8.decode(request.bodyBytes)) as Map<String, dynamic>,
    };
  } else if (request.method == 'GET') {
    if (request.contentLength != 0 ||
        !_allowed(url) ||
        request.headers.keys.any((key) => key.toLowerCase() != 'range')) {
      throw _error();
    }
    final range = request.headers['range'];
    if (range != null && !_validRange(range)) throw _error();
    final path = url.hasQuery ? '${url.path}?${url.query}' : url.path;
    fields = {'path': path, 'range': ?range};
  } else {
    fields = _attachmentFields(request);
  }
  final payload = utf8.encode(jsonEncode(fields));
  if (payload.length > (notification ? 8192 : 4096)) {
    throw _error(); // Matches the server Open metadata limit.
  }
  request.finalize();
  return payload;
}

final class _Read {
  final headers = Completer<http.StreamedResponse>();
  final body = StreamController<List<int>>();
  int? remaining;
  int queued = 0;
  bool opened = false;
  _Upload? upload;
  Timer? deadline;
  Timer? creditDeadline;
  int responseBytes = 0;

  void response(Uint8List payload) {
    if (headers.isCompleted) throw _error();
    final fields = jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
    final status = fields.remove('status') as int;
    remaining = fields.remove('content_length') as int?;
    if (status < 200 || status > 599 || (remaining ?? 0) < 0) throw _error();
    final values = <String, String>{if (remaining != null) 'content-length': '$remaining'};
    for (final name in ['content_type', 'content_range', 'accept_ranges']) {
      final value = fields.remove(name) as String?;
      if (value == null) continue;
      if (RegExp(r'[^\x20-\x7e]').hasMatch(value)) throw _error();
      values[name.replaceAll('_', '-')] = value;
    }
    if (fields.isNotEmpty) throw _error();
    // Count until delivery, including chunks waiting for listen or resume.
    final stream = body.stream.map((bytes) {
      queued--;
      return bytes;
    });
    headers.complete(http.StreamedResponse(stream, status, headers: values, contentLength: remaining));
  }

  void data(Uint8List payload) {
    if (!headers.isCompleted) throw _error();
    if (payload.isEmpty) return;
    responseBytes += payload.length;
    if (deadline != null && responseBytes > _maxBufferedGet) throw _error();
    if (queued >= _maxChunks) throw _error();
    if (remaining != null) {
      if (payload.length > remaining!) throw _error();
      remaining = remaining! - payload.length;
    }
    queued++;
    body.add(Uint8List.fromList(payload));
  }
}

/// GET, attachment transfers and text sockets on one authenticated frame stream. The owner manages the transport.
/// Use send for large downloads; get/read buffer at most 8 MiB per response.
final class ConnectReadClient extends http.BaseClient {
  ConnectReadClient({
    required this._origin,
    required this._sendFrame,
    required Stream<ConnectStreamFrame> frames,
  }) {
    final origin = _origin;
    if (origin.scheme != 'https' ||
        origin.host.isEmpty ||
        origin.port < 1 ||
        origin.port > 65535 ||
        origin.toString() != origin.origin && origin.toString() != '${origin.origin}/') {
      throw ArgumentError('Invalid Connect origin');
    }
    _input = frames.listen(_receive, onError: (Object _) => _shutdown(), onDone: _shutdown);
  }

  final Uri _origin;
  final Future<void> Function(ConnectStreamFrame) _sendFrame;
  StreamSubscription<ConnectStreamFrame>? _input;
  final _reads = <int, _Read>{};
  int _last = 0;
  int _writes = 0;
  Future<void> _tail = Future.value();
  bool _closed = false;
  bool _disconnected = false;

  final _sockets = <int, _StreamSocket>{};
  bool get _full =>
      _closed ||
      _last >= 0xfffffffe ||
      _reads.length + _sockets.length >= _maxChannels ||
      _writes >= _maxChannels * 2;

  Future<({bool available, bool enabled})> pushCapability() async {
    final reply = await get(_origin.resolve('/api/connect/push-capability'))
        .timeout(const Duration(seconds: 8));
    if (reply.statusCode != 200 || reply.bodyBytes.length > 128) throw _error();
    final body = jsonDecode(utf8.decode(reply.bodyBytes));
    if (body is! Map || body.length != 2 || body['available'] is! bool || body['enabled'] is! bool) {
      throw _error();
    }
    return (available: body['available'] as bool, enabled: body['enabled'] as bool);
  }

  /// Accept only an origin-form path. Await ready before sending text.
  WebSocketChannel openSocket(String path) {
    if (_full || !_allowedSocket(path)) throw _socketError();
    final id = ++_last;
    final socket = _sockets[id] = _StreamSocket(this, id);
    _write(
      ConnectStreamFrame(
        kind: ConnectStreamKind.open,
        id: id,
        payload: utf8.encode(jsonEncode({'socket': path})),
      ),
    );
    return socket;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_full) throw _error();
    final uploading = request.method == 'POST';
    if (uploading && _reads.values.any((r) => r.upload != null)) throw _error();
    final payload = _open(request, _origin);
    final id = ++_last;
    final read = _reads[id] = _Read();
    if (uploading) read.upload = _Upload((request as http.Request).bodyBytes);
    if (request.method != 'GET') {
      read.deadline = _timeout(id, const Duration(minutes: 2));
      if (uploading) read.creditDeadline = _timeout(id, const Duration(seconds: 15));
    }
    read.body.onCancel = () => _end(id, cancel: true);
    if (request is http.Abortable) {
      void abort() => _end(id, error: http.RequestAbortedException(), cancel: true);
      unawaited(request.abortTrigger?.then((_) => abort(), onError: (Object _) => abort()));
    }
    _write(ConnectStreamFrame(kind: ConnectStreamKind.open, id: id, payload: payload));
    return read.headers.future;
  }

  Timer _timeout(int id, Duration limit) => Timer(limit, () => _end(id, error: _error(), cancel: true));

  // Serialize writes so a racing cancel can never overtake its open.
  void _write(ConnectStreamFrame frame, {_StreamSocket? sender}) {
    _writes++;
    _tail = _tail.then((_) async {
      try {
        if (_disconnected) return;
        if (frame.kind == ConnectStreamKind.open) {
          final read = _reads[frame.id];
          final socket = _sockets[frame.id];
          if (read == null && socket == null) return;
          read?.opened = true;
          socket?._opened = true;
        }
        // A cancelled upload may still have one frame waiting behind other channels.
        if (sender == null &&
            (frame.kind == ConnectStreamKind.data || frame.kind == ConnectStreamKind.finish)) {
          final upload = _reads[frame.id]?.upload;
          if (upload == null) return;
          upload.sent(frame.kind);
        }
        if (sender != null && sender._discardPending) return;
        await _sendFrame(frame);
      } catch (_) {
        _shutdown();
      } finally {
        if (sender != null) sender._pending--;
        _writes--;
      }
    });
  }

  void _receive(ConnectStreamFrame frame) {
    final id = frame.id;
    final socket = _sockets[id];
    if (socket != null) {
      socket._receive(frame);
      return;
    }
    final read = _reads[id];
    if (read == null) return; // Late frames cannot match a reused ID.
    try {
      if (!read.opened || frame.payload.length > connectStreamMaxPayload) throw _error();
      final upload = read.upload;
      if (frame.kind == ConnectStreamKind.binary) {
        if (upload == null || frame.payload.isNotEmpty) throw _error();
        final next = upload.credit(id);
        read.creditDeadline?.cancel();
        if (next.kind == ConnectStreamKind.data) {
          read.creditDeadline = _timeout(id, const Duration(seconds: 15));
        }
        _write(next);
        return;
      }
      if (upload != null && !upload.finished && frame.kind != ConnectStreamKind.failure) throw _error();
      switch (frame.kind) {
        case ConnectStreamKind.response:
          read.response(frame.payload);
        case ConnectStreamKind.data:
          read.data(frame.payload);
        case ConnectStreamKind.finish:
          if (frame.payload.isNotEmpty || !read.headers.isCompleted || (read.remaining ?? 0) != 0) {
            throw _error();
          }
          _end(id);
        case ConnectStreamKind.failure:
          _end(id, error: _error());
        default:
          throw _error();
      }
    } catch (_) {
      _end(id, error: _error(), cancel: true);
    }
  }

  void _end(int id, {http.ClientException? error, bool cancel = false}) {
    final read = _reads.remove(id);
    if (read == null) return;
    read.deadline?.cancel();
    read.creditDeadline?.cancel();
    if (cancel && read.opened) {
      _write(ConnectStreamFrame(kind: ConnectStreamKind.cancel, id: id, payload: Uint8List(0)));
    }
    if (!read.headers.isCompleted) {
      read.headers.completeError(error ?? _error());
    } else if (error != null) {
      read.body.addError(error);
    }
    unawaited(read.body.close());
  }

  void _shutdown() {
    _disconnected = true;
    close();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _input?.cancel().ignore();
    for (final socket in _sockets.values.toList()) {
      socket._end(error: _socketError(), cancel: !_disconnected);
    }
    for (final id in _reads.keys.toList()) {
      _end(id, error: _error(), cancel: !_disconnected);
    }
  }

  @override
  Future<http.Response> get(Uri url, {Map<String, String>? headers}) async {
    final request = http.Request('GET', url);
    if (headers != null) request.headers.addAll(headers);
    final response = await send(request);
    final bytes = BytesBuilder();
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > _maxBufferedGet) throw _error();
      bytes.add(chunk);
    }
    return http.Response.bytes(bytes.takeBytes(), response.statusCode, headers: response.headers);
  }

  // BaseClient's status exceptions include the full URL (possibly a cursor).
  Future<http.Response> _checked(Uri url, Map<String, String>? headers) async {
    final response = await get(url, headers: headers);
    if (response.statusCode >= 400) throw _error();
    return response;
  }

  @override
  Future<String> read(Uri url, {Map<String, String>? headers}) async => (await _checked(url, headers)).body;
  @override
  Future<Uint8List> readBytes(Uri url, {Map<String, String>? headers}) async =>
      (await _checked(url, headers)).bodyBytes;
}
