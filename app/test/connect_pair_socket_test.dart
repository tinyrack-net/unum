import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:unum_app/src/connect/pair_client.dart';
import 'package:unum_app/src/connect/pair_flow.dart';
import 'package:unum_app/src/connect/pair_socket_io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _server = '12345678-1234-4234-8234-123456789abc';
const _account = '22345678-1234-4234-8234-123456789abc';
const _session = '32345678-1234-4234-8234-123456789abc';
const _paired = '{"type":"paired","session_id":"$_session","account_id":"$_account","stored":true}\n';

class _Request extends Fake implements HttpClientRequest {
  @override
  bool followRedirects = true;
}

class _Http extends Fake implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => _Request();
}

class _Socket extends Fake implements WebSocketChannel, WebSocketSink {
  @override
  WebSocketSink get sink => this;
  int closes = 0;
  @override
  Future<void> close([int? code, String? reason]) async {
    closes++;
  }
}

class _Harness {
  final urls = <Uri>[];
  final claimed = <String>[];
  final activated = <StoredPair>[];
  final forgotten = <StoredPair>[];
  final socket = _Socket();
  final connected = Completer<WebSocketChannel>();
  final activation = Completer<void>();
  final input = StreamController<Uint8List>();
  int aborts = 0;
  bool cancelOnClose = false;
  bool forgetFails = false;
  late PairOperation operation;
  final ConnectInvite invite;
  _Harness({bool remote = true, int lifetime = 60})
    : invite = ConnectInvite.fromJson({
        'v': 1,
        'server_id': _server,
        'invite_id': _session,
        'secret': 'A' * 43,
        'fingerprint': 'B' * 42 + 'A',
        'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + lifetime,
        'direct_url': 'https://direct.test:444',
        'relay_url': 'https://relay.test',
        'remote': remote,
        'push': true,
      }, now: DateTime.fromMillisecondsSinceEpoch(0));

  late final flow = testPairSocketFlow(
    name: 'phone',
    dial: (url) {
      urls.add(url);
      return (
        ready: connected.future,
        abort: () {
          aborts++;
        },
      );
    },
    open: (channel, invite, timeout) async => (
      deviceFingerprint: 'local',
      acceptStored: (session, account) async => session == _session && account == _account,
      forgetAccepted: () async {},
      plaintext: input.stream,
      write: (Uint8List bytes) {
        if (jsonDecode(utf8.decode(bytes))['type'] == 'claim') input.add(utf8.encode('{"type":"claimed"}\n'));
      },
      close: () {
        if (cancelOnClose) operation.cancel();
        return channel.sink.close().then<void>((_) {});
      },
    ),
    activate: (pair) {
      activated.add(pair);
      return (
        done: activation.future,
        cancel: () {
          aborts++;
        },
      );
    },
    forget: (pair) async {
      forgotten.add(pair);
      if (forgetFails) throw StateError(invite.secret);
    },
  );

  Future<void> start([Uri? endpoint]) {
    operation = flow(invite, endpoint ?? pairEndpoint(invite), claimed.add);
    return operation.done;
  }

  Future<void> store(WidgetTester tester, [String frame = _paired]) async {
    connected.complete(socket);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    input.add(utf8.encode(frame));
    await tester.pump();
  }
}

void main() {
  test('disabled without activation or supported Android', () {
    expect(pairSocketFlow(androidSdkInt: 29, name: 'phone'), isNull);
    expect(
      pairSocketFlow(androidSdkInt: 28, name: 'phone', activate: (_) => throw StateError('unexpected')),
      isNull,
    );
  });
  test('single HTTPS upgrade disables redirects before close', () async {
    final http = _Http();
    final client = singleUpgrade(http);
    final uri = Uri.https('example.test', '/');
    expect((await client.openUrl('GET', uri)).followRedirects, isFalse);
    await expectLater(client.openUrl('GET', uri), throwsA(ConnectPairFailure.transport));
    await expectLater(
      singleUpgrade(http).openUrl('GET', Uri.http('example.test', '/')),
      throwsA(ConnectPairFailure.transport),
    );
  });
  test('no connection before confirmation, on route substitution or expired invitation', () async {
    final h = _Harness();
    final flow = h.flow;
    expect(h.urls, isEmpty);
    await expectLater(
      flow(h.invite, Uri.parse('wss://direct.test:444/connect/v1/pair'), h.claimed.add).done,
      throwsA(ConnectPairFailure.protocol),
    );
    final expired = _Harness(lifetime: -1);
    await expectLater(expired.start(), throwsA(ConnectPairFailure.expired));
    expect(expired.urls, isEmpty);
    expect(h.urls, isEmpty);
  });
  for (final remote in [true, false]) {
    testWidgets('one selected WSS, local claim and confirmed activation (remote=$remote)', (tester) async {
      final h = _Harness(remote: remote);
      var done = false;
      final result = h.start().then((_) {
        done = true;
      });
      await h.store(tester);
      expect(
        h.urls.single.toString(),
        remote
            ? 'wss://relay.test/v1/pair/$_server/$_session/device'
            : 'wss://direct.test:444/connect/v1/pair',
      );
      expect(h.claimed, ['local']);
      expect(h.activated.single, (
        serverId: _server,
        serverCertSha256: h.invite.fingerprint,
        deviceFingerprint: 'local',
        accountId: _account,
        sessionId: _session,
      ));
      expect(done, isFalse);
      h.activation.complete();
      await result;
      h.operation.cancel();
      expect(h.forgotten, isEmpty);
      expect(h.socket.closes, 1);
    });
  }
  testWidgets('no relay fallback and no propagation of transport diagnostics', (tester) async {
    final h = _Harness();
    final check = expectLater(h.start(), throwsA(ConnectPairFailure.transport));
    h.connected.completeError(StateError(h.invite.secret));
    await check;
    expect(h.urls.single.host, 'relay.test');
  });
  for (final failure in [
    ConnectPairFailure.cancelled,
    ConnectPairFailure.timeout,
    ConnectPairFailure.expired,
  ]) {
    testWidgets('aborts pending dial, closes late socket: $failure', (tester) async {
      final h = _Harness(lifetime: failure == ConnectPairFailure.expired ? 4 : 60);
      final check = expectLater(h.start(), throwsA(failure));
      if (failure == ConnectPairFailure.cancelled) h.operation.cancel();
      await tester.pump(const Duration(seconds: 11));
      await check;
      h.connected.complete(h.socket);
      await tester.pump();
      expect(h.socket.closes, 1);
      expect(h.aborts, 1);
      expect(h.claimed, isEmpty);
    });
  }
  testWidgets('stored false never activates', (tester) async {
    final h = _Harness();
    final check = expectLater(h.start(), throwsA(ConnectPairFailure.protocol));
    await h.store(tester, _paired.replaceFirst('true', 'false'));
    await check;
    expect(h.activated, isEmpty);
  });
  testWidgets('cancel between native stored reply and continuation rolls back once', (tester) async {
    final h = _Harness()..cancelOnClose = true;
    final check = expectLater(h.start(), throwsA(ConnectPairFailure.cancelled));
    await h.store(tester);
    await check;
    expect(h.activated, isEmpty);
    expect(h.forgotten.single.sessionId, _session);
  });
  for (final failure in [
    ConnectPairFailure.cancelled,
    ConnectPairFailure.expired,
    PairSocketFailure.activation,
    PairSocketFailure.cleanup,
  ]) {
    testWidgets('activation rolls back: $failure', (tester) async {
      final h = _Harness()..forgetFails = failure == PairSocketFailure.cleanup;
      final check = expectLater(h.start(), throwsA(failure));
      await h.store(tester);
      if (failure == ConnectPairFailure.cancelled) {
        h.operation.cancel();
      } else if (failure == ConnectPairFailure.expired) {
        await tester.pump(const Duration(seconds: 61));
      } else {
        h.activation.completeError(StateError(h.invite.secret));
      }
      await check;
      if (!h.activation.isCompleted) {
        expect(h.aborts, 1);
        h.activation.complete();
        await tester.pump();
      }
      expect(h.forgotten.single, h.activated.single);
    });
  }
}
