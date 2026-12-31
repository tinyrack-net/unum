import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../core_client.dart';
import '../session.dart';
import 'native_tls.dart';
import 'pair_flow.dart';
import 'pair_socket_io.dart';
import 'relay_socket_io.dart';
import 'session_socket_io.dart';
import 'route_policy.dart';
import 'session_reference_io.dart';

void installSessionRestore(AppSession app) {
  if (!(Platform.isAndroid || Platform.isIOS)) return;
  app.mobileNotifications = true;
  app.restoreProtectedSession = () async {
    try {
      final ref = await SessionReference.restore();
      if (ref == null || app.hasSession || app.signedOut) return false;
      await activateStored(app, ref.pair, ref.directOrigin, ref.remote, restoring: true).done;
      return true;
    } catch (_) {
      // Offline and locked devices keep the registration; never repeat pairing.
      return false;
    }
  };
}

const _connectChannel = MethodChannel('net.tinyrack.unum/connect_tls');

Future<String> _claimName() async {
  final os = Platform.isAndroid ? 'Android' : 'iOS';
  try {
    final model = await _connectChannel.invokeMethod<String>('deviceModel');
    final label = model?.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]+'), ' ').trim() ?? '';
    if (label.isEmpty || label.toLowerCase() == 'unknown') return os;
    final suffix = ' · $os';
    final prefix = String.fromCharCodes(label.runes.take(80 - suffix.length)).trimRight();
    return '$prefix$suffix';
  } on MissingPluginException {
    return os;
  } on PlatformException {
    return os;
  }
}

/// Enter only from a user-confirmed invitation. Never persist the one-time QR.
PairFlow? mobileEntry(AppSession session) {
  if (session.isDemo || !(Platform.isAndroid || Platform.isIOS)) return null;
  return (invite, endpoint, onClaimed) {
    PairOperation? active;
    var cancelled = false;
    Future<void> start() async {
      final sdk = Platform.isAndroid ? await _connectChannel.invokeMethod<int>('sdkInt') : null;
      final name = await _claimName();
      if (cancelled || session.hasSession) throw StateError('Inactive attempt');
      final direct = invite.directUrl?.origin;
      final remote = invite.remote;
      final flow = pairSocketFlow(
        androidSdkInt: sdk ?? 0,
        name: name,
        activate: (pair) => activateStored(session, pair, direct, remote),
      );
      if (flow == null) throw UnsupportedError('Connect unavailable');
      final operation = active = flow(invite, endpoint, onClaimed);
      await operation.done;
    }

    return (
      done: start(),
      cancel: () {
        cancelled = true;
        active?.cancel();
      },
    );
  };
}

/// Dial only from the approved registration. Promotion happens after /api/me
/// verifies the same account. Never use AppSession.signedIn with a bearer.
PairOperation activateStored(
  AppSession app,
  StoredPair pair,
  String? direct,
  bool remote, {
  bool restoring = false,
}) {
  final reference = SessionReference(pair, direct, remote);
  final result = Completer<void>();
  late final RoutePolicy<NativeTls> policy;
  Timer? deadline;
  CoreConfig? installed;
  var stopped = false;
  var promoting = false;
  void networkChanged() {
    // replaceConnect also emits an activity resync signal. Don't dial on our own commit.
    if (!stopped && !promoting && installed != null) policy.networkChanged();
  }

  void detach() {
    if (stopped) return;
    stopped = true;
    deadline?.cancel();
    app.activity.networkChange.removeListener(networkChanged);
    policy.cancel();
  }

  void fail() {
    if (result.isCompleted) return;
    result.completeError(PairSocketFailure.activation);
    detach();
    if (promoting) app.cancelConnect();
  }

  Future<bool> promote(NativeTls tls, bool Function() current) async {
    final previous = installed;
    bool valid() => !stopped && current() && !tls.closing;
    if (!valid() || (previous != null && !identical(app.config, previous))) return false;
    promoting = true;
    try {
      final next = CoreConfig.connect(tls.reads(CoreConfig.connectOrigin));
      final ok = previous == null
          ? await app.openConnect(
              next,
              expectedAccount: pair.accountId,
              pushBinding: (serverId: pair.serverId, sessionId: pair.sessionId),
              current: valid,
              beforeCommit: restoring ? null : reference.remember,
            )
          : await app.replaceConnect(
              next,
              previous: previous,
              expectedAccount: pair.accountId,
              current: valid,
            );
      if (!ok || !identical(app.config?.connectClient, next.connectClient)) return false;
      installed = app.config;
      if (previous == null) {
        app.activity.networkChange.addListener(networkChanged);
        app.onConnectDispose = detach;
        app.clearProtectedSession = reference.clear;
      }
      final generation = installed;
      unawaited(
        tls.terminated.then((_) {
          if (!stopped &&
              !promoting &&
              identical(generation, installed) &&
              identical(app.config, installed)) {
            policy.disconnected(tls, SessionSocketFailure.transport);
          }
        }),
      );
      return true;
    } finally {
      promoting = false;
    }
  }

  policy = RoutePolicy<NativeTls>(
    direct: direct == null
        ? null
        : () =>
              SessionSocketFactory((directOrigin: direct, pair: pair))
                  .open(timeout: const Duration(seconds: 5)),
    relay: remote ? () => RelaySessionFactory(pair).open() : null,
    relayConsent: remote,
    classify: (e) => switch (e) {
      NativeSessionFailure.rejected => RouteFailure.rejected,
      SessionSocketFailure.cancelled => RouteFailure.cancelled,
      SessionSocketFailure.invalidRegistration => RouteFailure.permanent,
      _ => RouteFailure.transient,
    },
    close: (tls) => tls.close(),
    beforePromote: promote,
    onRejected: () {
      if (!result.isCompleted) {
        if (restoring) reference.clear().ignore();
        return fail();
      }
      if (installed != null && identical(app.config, installed)) unawaited(app.signOut());
    },
    onChanged: () {
      if (stopped) return;
      final live = policy.current;
      if (live == null) {
        if (!policy.retryScheduled && policy.failure != null) fail();
        return;
      }
      if (live.session.closing) {
        scheduleMicrotask(() => policy.disconnected(live.session, SessionSocketFailure.transport));
      } else if (!result.isCompleted) {
        deadline?.cancel();
        result.complete();
      }
    },
  );
  deadline = Timer(const Duration(seconds: 45), fail);
  policy.connect();
  return (done: result.future, cancel: fail);
}
