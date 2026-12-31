import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'invite.dart';
import 'native_tls.dart';
import 'pair_wire.dart';

enum ConnectPairFailure implements Exception { cancelled, expired, timeout, rejected, protocol, transport }

/// Test seam for the already authenticated byte stream. close owns the socket.
typedef PairChannel = ({
  String deviceFingerprint,
  Stream<Uint8List> plaintext,
  FutureOr<void> Function(Uint8List) write,
  Future<bool> Function(String sessionId, String accountId) acceptStored,
  Future<void> Function() forgetAccepted,
  FutureOr<void> Function() close,
});

typedef PairOpen = Future<PairChannel> Function(
  WebSocketChannel socket,
  ConnectInvite invite,
  Duration timeout,
);

Future<PairChannel> _openNative(WebSocketChannel socket, ConnectInvite invite, Duration timeout) async {
  final tls = await NativeTls.open(
    socket: socket,
    serverId: invite.serverId,
    serverCertSha256: invite.fingerprint,
    create: true,
    timeout: timeout,
  );
  return (
    deviceFingerprint: tls.deviceFingerprint,
    plaintext: tls.plaintext,
    write: tls.write,
    acceptStored: tls.acceptStored,
    forgetAccepted: tls.forgetAccepted,
    close: tls.close,
  );
}

/// Single use. Never replay a claim, including after a transport failure.
final class ConnectPairClient {
  ConnectPairClient({PairOpen? open}) : _open = open ?? _openNative;

  final PairOpen _open;
  final _result = Completer<ConnectPairResponse>();
  final _line = Uint8List(connectPairFrameBytes);
  int _length = 0;
  bool _started = false;
  bool _cancelled = false;
  bool _waiting = false;
  bool _claimed = false;
  late DateTime _expiry;
  late FutureOr<void> Function() _close;
  StreamSubscription<Uint8List>? _subscription;
  Timer? _expiryTimer, _timeoutTimer, _pollTimer;
  Future<void> _writing = Future.value();

  /// Takes ownership of [socket]. Success means native storage was confirmed.
  /// [onClaimed] receives the local device fingerprint, not the server pin.
  Future<ConnectPairResponse> pair({
    required WebSocketChannel socket,
    required ConnectInvite invite,
    required String name,
    required void Function(String) onClaimed,
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (_started) throw StateError('Pairing already started');
    _started = true;
    _close = () async {
      await socket.sink.close();
    };
    _expiry = DateTime.fromMillisecondsSinceEpoch(invite.expiresAt * 1000, isUtc: true);
    final remaining = _expiry.difference(DateTime.now());
    if (_cancelled) {
      _fail(ConnectPairFailure.cancelled);
    } else if (remaining <= Duration.zero) {
      _fail(ConnectPairFailure.expired);
    } else if (timeout <= Duration.zero) {
      _fail(ConnectPairFailure.timeout);
    } else {
      _expiryTimer = Timer(remaining, () => _fail(ConnectPairFailure.expired));
      _arm(timeout);
      unawaited(_start(socket, invite, name, onClaimed, timeout));
    }
    return _result.future;
  }

  void cancel() {
    _cancelled = true;
    if (_started) _fail(ConnectPairFailure.cancelled);
  }

  bool get _active {
    if (_result.isCompleted) return false;
    if (DateTime.now().isBefore(_expiry)) return true;
    _fail(ConnectPairFailure.expired);
    return false;
  }

  void _arm(Duration timeout) {
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(timeout, () => _fail(ConnectPairFailure.timeout));
  }

  Future<void> _start(
    WebSocketChannel socket,
    ConnectInvite invite,
    String name,
    void Function(String) onClaimed,
    Duration timeout,
  ) async {
    try {
      final tls = await _open(socket, invite, timeout);
      if (_result.isCompleted) {
        Future.sync(tls.close).ignore();
        return;
      }
      _close = tls.close;
      if (!_active) return;
      final claim = connectClaimFrame(invite, name);
      _subscription = tls.plaintext.listen(
        (bytes) => _receive(bytes, tls, onClaimed, timeout),
        onError: (Object _) => _fail(ConnectPairFailure.transport),
        onDone: () => _fail(ConnectPairFailure.transport),
      );
      _send(tls, claim, timeout);
    } on FormatException {
      _fail(ConnectPairFailure.protocol);
    } on TimeoutException {
      _fail(ConnectPairFailure.timeout);
    } catch (_) {
      _fail(ConnectPairFailure.transport);
    }
  }

  void _send(PairChannel tls, String frame, Duration timeout) {
    if (!_active) return;
    _arm(timeout);
    _waiting = true;
    _writing = Future<void>.sync(() => tls.write(utf8.encode(frame))).catchError((Object _) {
      _fail(ConnectPairFailure.transport);
    });
  }

  void _receive(Uint8List bytes, PairChannel tls, void Function(String) onClaimed, Duration timeout) {
    if (!_active || bytes.isEmpty) return;
    // Exactly one response per request. No read-ahead, even a partial next line.
    if (!_waiting || bytes.length > _line.length - _length) return _fail(ConnectPairFailure.protocol);
    _line.setRange(_length, _length + bytes.length, bytes);
    _length += bytes.length;
    final lf = bytes.indexOf(10);
    if (lf < 0 && _length < _line.length) return;
    if (lf != bytes.length - 1) return _fail(ConnectPairFailure.protocol);
    _waiting = false;
    try {
      final line = utf8.decode(Uint8List.sublistView(_line, 0, _length));
      _line.fillRange(0, _length, 0);
      _length = 0;
      final reply = ConnectPairResponse.parse(line);
      switch (reply.state) {
        case ConnectPairState.error:
          return _fail(ConnectPairFailure.rejected);
        case ConnectPairState.claimed:
          if (_claimed) return _fail(ConnectPairFailure.protocol);
          _claimed = true;
          onClaimed(tls.deviceFingerprint);
        case ConnectPairState.pending:
          if (!_claimed) return _fail(ConnectPairFailure.protocol);
        case ConnectPairState.paired:
          if (!_claimed) return _fail(ConnectPairFailure.protocol);
          // The last frame ends network I/O. Only local acceptance remains.
          _subscription!.pause();
          _arm(timeout);
          unawaited(_accept(tls, reply));
          return;
      }
      if (!_active) return;
      unawaited(
        _writing.then((_) {
          if (!_active) return;
          _timeoutTimer?.cancel();
          _pollTimer = Timer(const Duration(seconds: 1), () => _send(tls, connectPollFrame(), timeout));
        }),
      );
    } catch (_) {
      _fail(ConnectPairFailure.protocol);
    }
  }

  Future<void> _accept(PairChannel tls, ConnectPairResponse reply) async {
    try {
      if (!await tls.acceptStored(reply.sessionId!, reply.accountId!)) {
        return _fail(ConnectPairFailure.rejected);
      }
      // No await between checking the first terminal outcome and committing.
      if (!_active) {
        await tls.forgetAccepted();
        return;
      }
      _result.complete(reply);
      _stop();
    } on TimeoutException {
      _fail(ConnectPairFailure.timeout);
    } catch (_) {
      _fail(ConnectPairFailure.transport);
    }
  }

  void _fail(ConnectPairFailure reason) {
    if (_result.isCompleted) return;
    _result.completeError(reason);
    _stop();
  }

  void _stop() {
    _expiryTimer?.cancel();
    _timeoutTimer?.cancel();
    _pollTimer?.cancel();
    _line.fillRange(0, _length, 0);
    // A stuck or failing transport close must not mask the terminal outcome.
    final subscription = _subscription;
    if (subscription != null) Future.sync(subscription.cancel).ignore();
    Future.sync(_close).ignore();
  }
}
