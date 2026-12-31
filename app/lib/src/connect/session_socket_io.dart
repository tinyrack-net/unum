import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'activation_wire.dart';
import 'native_tls.dart';
import 'pair_socket_io.dart';

typedef SessionRegistration = ({String directOrigin, StoredPair pair});
typedef SessionOperation = ({Future<NativeTls> done, void Function() cancel});

enum SessionSocketFailure implements Exception { invalidRegistration, transport, timeout, cancelled }

final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
final _pin = RegExp(r'^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$');
final _label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');

Uri _endpoint(SessionRegistration registration) {
  const invalid = SessionSocketFailure.invalidRegistration;
  final (:directOrigin, :pair) = registration;
  if (![pair.serverId, pair.accountId, pair.sessionId].every(_uuid.hasMatch) ||
      ![pair.deviceFingerprint, pair.serverCertSha256].every(_pin.hasMatch)) {
    throw invalid;
  }
  // Accept only the persisted canonical origin, before any path normalization.
  if (directOrigin.length > 270) throw invalid;
  final uri = Uri.tryParse(directOrigin);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.port < 1 ||
      uri.port > 65535 ||
      directOrigin != uri.origin) {
    throw invalid;
  }
  final host = uri.host;
  final labels = host.split('.');
  if (host.contains(':') || RegExp(r'^(?:[0-9]+|0x[0-9a-f]*)$').hasMatch(labels.last)) {
    final ip = InternetAddress.tryParse(host);
    if (host.contains('%') || ip == null || (!host.contains(':') && ip.address != host)) throw invalid;
  } else if (host.length > 253 || !labels.every(_label.hasMatch)) {
    throw invalid;
  }
  if ([
    pair.serverId,
    pair.accountId,
    pair.sessionId,
    pair.deviceFingerprint,
    pair.serverCertSha256,
  ].any((value) => host.contains(value.toLowerCase()))) {
    throw invalid;
  }
  return uri.replace(scheme: 'wss', path: ConnectActivationWire.path);
}

/// Bound once to a trusted stored registration. No per-attempt URL or headers.
/// The caller owns the returned transport; opening it does not sign in.
final class SessionSocketFactory {
  final StoredPair _pair;
  final Uri _endpointUri;
  final PairDial _dial;

  SessionSocketFactory(SessionRegistration registration)
    : _pair = registration.pair,
      _endpointUri = _endpoint(registration),
      _dial = dialConnectSocket;

  @visibleForTesting
  SessionSocketFactory.test(SessionRegistration registration, this._dial)
    : _pair = registration.pair,
      _endpointUri = _endpoint(registration);

  SessionOperation open({Duration timeout = const Duration(seconds: 15)}) {
    final result = Completer<NativeTls>();
    void Function()? abort;
    Timer? timer;
    void fail(Object error) {
      if (result.isCompleted) return;
      timer?.cancel();
      result.completeError(error);
      final cleanup = abort;
      if (cleanup != null) Future.sync(cleanup).ignore();
    }

    Future<void> run() async {
      if (timeout <= Duration.zero) return fail(SessionSocketFailure.timeout);
      timer = Timer(timeout, () => fail(SessionSocketFailure.timeout));
      bool opening = false;
      try {
        final pending = _dial(_endpointUri);
        abort = pending.abort;
        final socket = await pending.ready;
        if (result.isCompleted) {
          Future.sync(() => socket.sink.close()).ignore();
          return;
        }
        // NativeTls owns the socket even on failure. Interrupt pending I/O,
        // but still observe a racing successful handshake and release it.
        abort = () => Future.sync(() => socket.sink.close()).ignore();
        opening = true;
        final session = await NativeTls.openSession(
          socket: socket,
          serverId: _pair.serverId,
          serverCertSha256: _pair.serverCertSha256,
          accountId: _pair.accountId,
          sessionId: _pair.sessionId,
          deviceFingerprint: _pair.deviceFingerprint,
          timeout: timeout,
        );
        timer?.cancel();
        if (result.isCompleted) {
          session.close().ignore();
        } else {
          abort = null;
          result.complete(session);
        }
      } catch (error) {
        if (opening) abort = null;
        fail(
          error is TimeoutException
              ? SessionSocketFailure.timeout
              : opening && error is NativeSessionFailure
              ? error
              : SessionSocketFailure.transport,
        );
      }
    }

    unawaited(run());
    return (done: result.future, cancel: () => fail(SessionSocketFailure.cancelled));
  }
}
