import 'dart:async';

import 'package:flutter/services.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'native_tls.dart';
import 'pair_socket_io.dart';
import 'session_socket_io.dart';

/// The registered origin and both bearer credentials stay in native code.
/// Neither transport success nor an outer WebSocket implies server approval.
final class RelaySessionFactory {
  final StoredPair pair;
  const RelaySessionFactory(this.pair);

  SessionOperation open({Duration timeout = const Duration(seconds: 20)}) {
    final result = Completer<NativeTls>();
    final socket = _NativeRelay();
    void fail(Object reason) {
      if (result.isCompleted) return;
      result.completeError(reason);
      socket.close().ignore();
    }

    Future<void> run() async {
      if (timeout <= Duration.zero) return fail(SessionSocketFailure.timeout);
      final timer = Timer(timeout, () => fail(SessionSocketFailure.timeout));
      try {
        await socket.start(pair);
        if (result.isCompleted) return;
        final session = await NativeTls.openSession(
          socket: socket,
          serverId: pair.serverId,
          serverCertSha256: pair.serverCertSha256,
          accountId: pair.accountId,
          sessionId: pair.sessionId,
          deviceFingerprint: pair.deviceFingerprint,
          timeout: timeout,
        );
        if (result.isCompleted) {
          await session.close();
        } else {
          result.complete(session);
        }
      } catch (error) {
        fail(
          error is NativeSessionFailure
              ? error
              : error is TimeoutException
              ? SessionSocketFailure.timeout
              : SessionSocketFailure.transport,
        );
      } finally {
        timer.cancel();
      }
    }

    unawaited(run());
    return (done: result.future, cancel: () => fail(SessionSocketFailure.cancelled));
  }
}

final class _NativeRelay extends StreamChannelMixin<dynamic> implements WebSocketChannel, WebSocketSink {
  static const _bridge = MethodChannel('net.tinyrack.unum/connect_tls');
  final _input = StreamController<Uint8List>();
  final _closed = Completer<void>();
  final _established = Completer<void>();
  String? _id;
  Future<void> _tail = Future.value();
  bool _reading = false;
  int _queued = 0;
  bool _ended = false;

  _NativeRelay() {
    ready.ignore();
    _input.onListen = _pump;
    _input.onResume = _pump;
    _input.onCancel = () => close().ignore();
  }

  Future<void> start(StoredPair pair) async {
    final handle = await _bridge.invokeMethod<String>('openRelay', {
      'serverId': pair.serverId,
      'serverCertSha256': pair.serverCertSha256,
      'accountId': pair.accountId,
      'sessionId': pair.sessionId,
    });
    if (handle == null || handle.isEmpty) throw SessionSocketFailure.transport;
    if (_ended) return _release(handle);
    _id = handle;
    _established.complete();
  }

  void _pump() {
    if (_ended || _reading || _input.isPaused || !_input.hasListener || _id == null) return;
    _reading = true;
    unawaited(_read());
  }

  Future<void> _read() async {
    try {
      final data = await _bridge.invokeMethod<Uint8List>('readRelay', {'id': _id});
      if (_ended) return;
      if (data == null) {
        await close();
        return;
      }
      if (data.isEmpty || data.length > 65536) throw SessionSocketFailure.transport;
      _input.add(data);
      // Let listeners apply backpressure before dispatching another platform call.
      scheduleMicrotask(_pump);
    } catch (_) {
      _fail();
    } finally {
      _reading = false;
    }
  }

  @override
  void add(dynamic value) {
    if (_ended ||
        _id == null ||
        value is! Uint8List ||
        value.isEmpty ||
        value.length > 65536 ||
        _queued >= 32) {
      _fail();
      throw SessionSocketFailure.transport;
    }
    final bytes = Uint8List.fromList(value);
    _queued++;
    _tail = _tail.then((_) async {
      try {
        if (!_ended) {
          await _bridge
              .invokeMethod<void>('writeRelay', {'id': _id, 'data': bytes})
              .timeout(const Duration(seconds: 15));
        }
      } catch (_) {
        _fail();
      } finally {
        _queued--;
      }
    });
  }

  void _fail() {
    if (!_ended && _input.hasListener) _input.addError(SessionSocketFailure.transport);
    close().ignore();
  }

  Future<void> _release(String id) async {
    try {
      await _bridge.invokeMethod<void>('closeRelay', {'id': id}).timeout(const Duration(seconds: 5));
    } catch (_) {
      /* No platform diagnostic leaves the bridge. */
    }
  }

  @override
  Future<void> close([int? code, String? reason]) {
    if (_ended) return done;
    _ended = true;
    if (!_established.isCompleted) _established.completeError(SessionSocketFailure.cancelled);
    unawaited(_input.close());
    final handle = _id;
    _id = null;
    if (handle == null) {
      _closed.complete();
    } else {
      _closed.complete(_release(handle));
    }
    return done;
  }

  @override
  void addError(Object error, [StackTrace? trace]) => _fail();
  @override
  Future<void> addStream(Stream<dynamic> stream) async {
    await for (final value in stream) {
      add(value);
      await _tail;
    }
  }

  @override
  WebSocketSink get sink => this;
  @override
  Stream<Uint8List> get stream => _input.stream;
  @override
  Future<void> get done => _closed.future;
  @override
  Future<void> get ready => _established.future;
  @override
  String? get protocol => null;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
}
