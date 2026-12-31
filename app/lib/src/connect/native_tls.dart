import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'read_client.dart';
import 'stream_wire.dart';

/// Do not propagate native errors, channel arguments or peer close reasons.
final class NativeTlsException implements Exception {
  const NativeTlsException();
}

/// Only authenticated session responses can distinguish a revoked session
/// from a temporary server-side outage. Never infer revocation from socket errors.
enum NativeSessionFailure implements Exception { rejected, unavailable }

/// Owns one WebSocket and one platform TLS context. Only the platform has
/// access to the signing key and verifies the server pin before setting ready.
final class NativeTls {
  static const _channel = MethodChannel('net.tinyrack.unum/connect_tls', StandardMethodCodec());
  final WebSocketChannel _socket;
  final Duration _timeout;
  final String _serverId, _pin;
  bool _activation = false;
  NativeSessionFailure? _sessionFailure;
  bool _accepting = false;
  String? _acceptedSession;
  final _output = StreamController<Uint8List>();
  final _handshake = Completer<void>();
  final _termination = Completer<void>();
  Future<void> get terminated => _termination.future;
  bool get closing => _closing != null;
  StreamSubscription<dynamic>? _input;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  String? _id;
  late final String _fingerprint;
  bool _ready = false;
  Completer<String>? _pushReply;
  Future<void> _frameTail = Future.value();

  NativeTls._(this._socket, this._timeout, this._serverId, this._pin) {
    _output.onCancel = () => unawaited(close());
  }

  String get deviceFingerprint => _fingerprint;

  /// Single subscription; chunks need not correspond to application frames.
  Stream<Uint8List> get plaintext => _output.stream;

  /// Takes ownership even on failure. No writable session escapes before ready.
  static Future<NativeTls> open({
    required WebSocketChannel socket,
    required String serverId,
    required String serverCertSha256,
    required bool create,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final tls = NativeTls._(socket, timeout, serverId, serverCertSha256);
    try {
      await tls._start('open', {'create': create}).timeout(timeout);
      if (!tls._ready || tls._closing != null) throw const NativeTlsException();
      return tls;
    } catch (error) {
      unawaited(tls.close());
      throw _safe(error);
    }
  }

  /// Reconnect only with a previously accepted native session. No pairing
  /// fallback. The native endpoint authenticates the binding and waits for
  /// the protected server acknowledgement before reporting ready.
  static Future<NativeTls> openSession({
    required WebSocketChannel socket,
    required String serverId,
    required String serverCertSha256,
    required String accountId,
    required String sessionId,
    required String deviceFingerprint,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final tls = NativeTls._(socket, timeout, serverId, serverCertSha256).._activation = true;
    try {
      final uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
      if (![serverId, accountId, sessionId].every(uuid.hasMatch) || deviceFingerprint.length != 43) {
        throw const NativeTlsException();
      }
      await tls
          ._start('openSession', {
            'accountId': accountId,
            'sessionId': sessionId,
          }, expectedDevice: deviceFingerprint)
          .timeout(timeout);
      if (!tls._ready || tls._closing != null) throw const NativeTlsException();
      return tls;
    } catch (error) {
      unawaited(tls.close());
      throw tls._sessionFailure ?? _safe(error);
    }
  }

  static Exception _safe(Object error) =>
      error is TimeoutException ? TimeoutException('TLS operation timed out') : const NativeTlsException();

  Future<void> _start(String method, Map<String, Object> fields, {String? expectedDevice}) async {
    final serverId = _serverId;
    final pin = _pin;
    await _socket.ready;
    if (_closing != null) return;
    if (serverId.trim().isEmpty ||
        pin.length != 43 ||
        base64Url.encode(base64Url.decode('$pin=')) != '$pin=') {
      throw const NativeTlsException();
    }
    final result = await _channel.invokeMethod<Map>(method, {
      'serverId': serverId,
      'serverCertSha256': pin,
      ...fields,
    });
    final id = result?['id'];
    if (id is! String || id.isEmpty) throw const NativeTlsException();
    // A platform call cannot be cancelled by Future.timeout.
    if (_closing != null) return _release(id);
    _id = id;
    final der = result!['certificate'];
    if (der is! Uint8List || der.isEmpty) throw const NativeTlsException();
    _fingerprint = base64Url.encode(sha256.convert(der).bytes).replaceAll('=', '');
    if (_activation && (_fingerprint != expectedDevice || result['ready'] != false)) {
      throw const NativeTlsException();
    }
    _apply(result, certificate: der);
    _input = _socket.stream.listen(_receive, onError: (Object _) => _fail(), onDone: _fail);
    await _handshake.future;
  }

  void _apply(Map? result, {Uint8List? certificate}) {
    if (_closing != null) throw const NativeTlsException();
    final ready = result?['ready'];
    final outbound = result?['outbound'];
    final plaintext = result?['plaintext'];
    if (ready is! bool ||
        outbound is! Uint8List ||
        plaintext is! Uint8List ||
        (!ready && (_ready || plaintext.isNotEmpty))) {
      throw const NativeTlsException();
    }
    if (certificate != null) _socket.sink.add(certificate);
    if (outbound.isNotEmpty) _socket.sink.add(outbound);
    if (ready && !_ready) {
      _ready = true;
      _handshake.complete();
    }
    if (result!.containsKey('pushResult')) {
      final pending = _pushReply;
      final status = result['pushResult'];
      if (!_activation ||
          !ready ||
          pending == null ||
          pending.isCompleted ||
          !const {'enabled', 'disabled', 'denied', 'unavailable'}.contains(status)) {
        throw const NativeTlsException();
      }
      pending.complete(status as String);
    }
    if (plaintext.isNotEmpty) _output.add(plaintext);
  }

  void _receive(dynamic frame) {
    if (frame is! List<int> || frame.isEmpty) return _fail();
    _input!.pause(_step('receive', Uint8List.fromList(frame)).catchError((Object _) {}));
  }

  Future<void> write(Uint8List data) {
    if (_activation || !_ready || _accepting || _closing != null) {
      return Future.error(const NativeTlsException());
    }
    return _step('write', Uint8List.fromList(data));
  }

  /// A session accepts only framed requests after the native activation ack.
  /// Pairing writes never share this path. A frame may span TLS records.
  ConnectReadClient reads(Uri origin) {
    if (!_activation || !_ready || _closing != null) throw const NativeTlsException();
    return ConnectReadClient(origin: origin, frames: _frames(), sendFrame: _writeRead);
  }

  Stream<ConnectStreamFrame> _frames() async* {
    final decoder = ConnectStreamDecoder();
    try {
      await for (final chunk in plaintext) {
        for (final frame in decoder.feed(chunk)) {
          yield frame;
        }
      }
      decoder.finish();
    } finally {
      await close();
    }
  }

  // Never inject control bytes between fragments of a large application frame.
  Future<void> _serializedFrame(Future<void> Function() action) {
    final pending = _frameTail.then((_) => action());
    _frameTail = pending.catchError((Object _) {});
    return pending;
  }

  Future<String> changeSessionPush(bool enabled) async {
    if (!_activation || !_ready || closing || _pushReply != null) throw const NativeTlsException();
    final reply = _pushReply = Completer<String>();
    try {
      await _serializedFrame(() async {
        if (closing) throw const NativeTlsException();
        final op = _tail.then((_) async {
          if (closing) throw const NativeTlsException();
          final step = await _channel.invokeMethod<Map>('changeSessionPush', {
            'id': _id!,
            'enabled': enabled,
          });
          _apply(step);
        });
        _tail = op.catchError((Object _) {});
        await op.timeout(_timeout);
      });
      return await reply.future.timeout(const Duration(seconds: 35));
    } catch (_) {
      // A late status must not be attributed to another gesture.
      if (!closing) unawaited(close());
      throw const NativeTlsException();
    } finally {
      _pushReply = null;
    }
  }

  Future<void> _writeRead(ConnectStreamFrame frame) => _serializedFrame(() => _sendRead(frame));

  Future<void> _sendRead(ConnectStreamFrame frame) async {
    if (!_activation ||
        !_ready ||
        _closing != null ||
        (frame.kind != ConnectStreamKind.open &&
            frame.kind != ConnectStreamKind.cancel &&
            frame.kind != ConnectStreamKind.data &&
            frame.kind != ConnectStreamKind.finish &&
            frame.kind != ConnectStreamKind.text)) {
      throw const NativeTlsException();
    }
    final data = frame.encode();
    for (var offset = 0; offset < data.length; offset += 16384) {
      final end = offset + 16384;
      await _step('write', Uint8List.sublistView(data, offset, end > data.length ? data.length : end));
    }
  }

  /// Terminal operation. The pair client bounds the wait, but must observe
  /// even a late native success so it can undo an abandoned handoff.
  Future<bool> acceptStored(String sessionId, String accountId) {
    final id = _id;
    if (_activation || !_ready || _accepting || _closing != null || id == null) {
      return Future.error(const NativeTlsException());
    }
    _accepting = true;
    // The server can hang up immediately after sending its final reply.
    _input!.pause();
    final operation = _tail.then((_) async {
      if (_closing != null) throw const NativeTlsException();
      try {
        final result = await _channel.invokeMethod<Object>('acceptStored', {
          'id': id,
          'sessionId': sessionId,
          'accountId': accountId,
        });
        if (result != true) return false;
        _acceptedSession = sessionId;
        return true;
      } catch (error) {
        throw _safe(error);
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  /// Only the exact session accepted on this context, even after close.
  Future<void> forgetAccepted() async {
    final sessionId = _acceptedSession;
    if (sessionId == null) return;
    _acceptedSession = null;
    await _cleanup(
      () => _channel.invokeMethod<void>('forgetDevice', {
        'serverId': _serverId,
        'serverCertSha256': _pin,
        'sessionId': sessionId,
      }),
    );
  }

  Future<void> _step(String method, Uint8List data) {
    final operation = _tail.then((_) async {
      if (_closing != null) throw const NativeTlsException();
      final result = await _channel.invokeMethod<Map>(method, {'id': _id!, 'data': data});
      _apply(result);
    });
    // Keep the real call in the queue even after the caller times out. Close
    // must never race a still-running native operation on the same context.
    final bounded = operation.timeout(_timeout).catchError((Object error) {
      if (_activation && method == 'receive' && error is PlatformException && _closing == null) {
        _sessionFailure = switch (error.code) {
          'connect_session_rejected' => NativeSessionFailure.rejected,
          'connect_session_unavailable' => NativeSessionFailure.unavailable,
          _ => null,
        };
      }
      final failure = _sessionFailure ?? _safe(error);
      _fail(failure);
      throw failure;
    });
    _tail = operation.catchError((Object _) => _fail());
    return bounded;
  }

  void _fail([Exception error = const NativeTlsException()]) {
    if (_closing != null) return;
    if (_ready) _output.addError(error);
    unawaited(close());
  }

  Future<void> close() => _closing ??= _shutdown();

  Future<void> _shutdown() async {
    if (!_termination.isCompleted) _termination.complete();
    final pending = _pushReply;
    if (pending != null && !pending.isCompleted) pending.complete('unavailable');
    if (!_handshake.isCompleted) _handshake.complete();
    unawaited(_output.close());
    final id = _id;
    await Future.wait([
      if (_input != null) _cleanup(() => _input!.cancel()),
      _cleanup(() async {
        await _socket.sink.close();
      }),
      if (id != null) _cleanup(() => _tail.then((_) => _release(id))),
    ]);
  }

  Future<void> _release(String id) => _channel.invokeMethod<void>('close', {'id': id});

  Future<void> _cleanup(Future<void> Function() action) async {
    try {
      await action().timeout(_timeout);
    } catch (_) {
      // Best effort; never forward platform diagnostics.
    }
  }
}
