import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'pair_client.dart';
import 'pair_flow.dart';

/// No URL, invitation, bearer token or platform response crosses this boundary.
typedef StoredPair = ({
  String serverId,
  String serverCertSha256,
  String deviceFingerprint,
  String sessionId,
  String accountId,
});

/// Complete only after real pinned session activation. cancel must prevent commit.
typedef ActivatePair = PairOperation Function(StoredPair pair);

enum PairSocketFailure implements Exception { activation, cleanup }

/// The caller supplies the actual Android SDK level. ConnectPage invokes the
/// returned flow only on explicit confirmation, never while parsing a scan.
PairFlow? pairSocketFlow({required int androidSdkInt, required String name, ActivatePair? activate}) {
  if ((!Platform.isIOS && androidSdkInt < 29) || activate == null) return null;
  return nativePairFlow(_flow(name, activate, dialConnectSocket, null, _forget));
}

Future<void> _forget(StoredPair pair) => const MethodChannel('net.tinyrack.unum/connect_tls')
    .invokeMethod<void>('forgetDevice', {
      'serverId': pair.serverId,
      'serverCertSha256': pair.serverCertSha256,
      'sessionId': pair.sessionId,
    });

typedef PairDial = ({Future<WebSocketChannel> ready, void Function() abort}) Function(Uri endpoint);

@visibleForTesting
PairFlow testPairSocketFlow({
  required String name,
  required ActivatePair activate,
  required PairDial dial,
  required PairOpen open,
  required Future<void> Function(StoredPair) forget,
}) => _flow(name, activate, dial, open, forget);

// WebSocket.connect handles the RFC 6455 handshake. Its customClient.openUrl
// hook runs before request.close, so redirects cannot trigger another GET.
class _Upgrade implements HttpClient {
  _Upgrade(this.client);
  final HttpClient client;
  bool used = false;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (used || method != 'GET' || url.scheme != 'https') throw ConnectPairFailure.transport;
    used = true;
    final request = await client.openUrl(method, url);
    request.followRedirects = false;
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw ConnectPairFailure.transport;
}

@visibleForTesting
HttpClient singleUpgrade(HttpClient client) => _Upgrade(client);

const _timeout = Duration(seconds: 10);
({Future<WebSocketChannel> ready, void Function() abort}) dialConnectSocket(Uri endpoint) {
  final client = HttpClient()..connectionTimeout = _timeout;
  Future<WebSocketChannel> connect() async {
    try {
      final socket = await WebSocket.connect(
        endpoint.toString(),
        customClient: _Upgrade(client),
        compression: CompressionOptions.compressionOff,
      );
      return IOWebSocketChannel(socket);
    } finally {
      client.close(force: true); // upgraded sockets are detached
    }
  }

  return (ready: connect(), abort: () => client.close(force: true));
}

PairFlow _flow(
  String name,
  ActivatePair activate,
  PairDial dial,
  PairOpen? open,
  Future<void> Function(StoredPair) forget,
) {
  return (invite, endpoint, onClaimed) {
    final client = ConnectPairClient(open: open);
    final stopped = Completer<void>();
    final expiry = DateTime.fromMillisecondsSinceEpoch(invite.expiresAt * 1000, isUtc: true);
    ConnectPairFailure? reason;
    void Function()? abort;
    Timer? deadline;
    bool finished = false;
    bool cleanupFailed = false;

    void stop(ConnectPairFailure failure) {
      if (finished || stopped.isCompleted) return;
      reason = failure;
      stopped.complete();
      try {
        abort?.call();
      } catch (_) {
        cleanupFailed = true;
      }
    }

    void check() {
      if (!DateTime.now().isBefore(expiry)) stop(ConnectPairFailure.expired);
      if (reason != null) throw reason!;
    }

    Future<T> interruptible<T>(Future<T> task) =>
        Future.any([task, stopped.future.then<T>((_) => throw reason!)]);

    Future<void> run() async {
      StoredPair? saved;
      try {
        check();
        final selected = pairEndpoint(invite);
        if (endpoint != selected || selected.toString().toLowerCase().contains(invite.secret.toLowerCase())) {
          throw ConnectPairFailure.protocol;
        }
        deadline = Timer(expiry.difference(DateTime.now()), () => stop(ConnectPairFailure.expired));
        final pending = dial(selected);
        abort = pending.abort;
        final timer = Timer(_timeout, () => stop(ConnectPairFailure.timeout));
        WebSocketChannel? arrived;
        try {
          await interruptible(
            pending.ready.then((channel) {
              if (stopped.isCompleted) {
                Future.sync(() => channel.sink.close()).ignore();
              } else {
                arrived = channel;
              }
              return channel;
            }),
          );
        } finally {
          timer.cancel();
        }
        if (reason != null) {
          if (arrived != null) Future.sync(() => arrived!.sink.close()).ignore();
          throw reason!;
        }
        abort = client.cancel;
        String? fingerprint;
        // Do not race this future against cancellation: an already resolved
        // stored reply must still be observed and rolled back.
        final reply = await client.pair(
          socket: arrived!,
          invite: invite,
          name: name,
          onClaimed: (value) {
            check();
            fingerprint = value;
            onClaimed(value);
          },
        );
        if (!reply.stored || fingerprint == null) throw ConnectPairFailure.protocol;
        saved = (
          serverId: invite.serverId,
          serverCertSha256: invite.fingerprint,
          deviceFingerprint: fingerprint!,
          sessionId: reply.sessionId!,
          accountId: reply.accountId!,
        );
        check();
        try {
          final activation = activate(saved);
          abort = activation.cancel;
          if (stopped.isCompleted) activation.cancel();
          await interruptible(activation.done);
        } catch (_) {
          throw PairSocketFailure.activation;
        }
        check();
      } catch (error) {
        finished = true;
        if (saved != null) {
          try {
            await forget(saved).timeout(_timeout);
          } catch (_) {
            cleanupFailed = true;
          }
        }
        if (cleanupFailed) throw PairSocketFailure.cleanup;
        if (reason != null) throw reason!;
        if (error is ConnectPairFailure || error is PairSocketFailure) rethrow;
        if (error is TimeoutException) throw ConnectPairFailure.timeout;
        throw ConnectPairFailure.transport;
      } finally {
        finished = true;
        deadline?.cancel();
      }
    }

    return (done: run(), cancel: () => stop(ConnectPairFailure.cancelled));
  };
}
