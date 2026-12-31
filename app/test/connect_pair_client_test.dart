import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:unum_app/src/connect/pair_client.dart';
import 'package:unum_app/src/connect/pair_wire.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _Socket implements WebSocketChannel, WebSocketSink {
  int closed = 0;
  @override
  WebSocketSink get sink => this;
  @override
  Future<void> close([int? code, String? reason]) async {
    closed++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _id = '12345678-1234-4234-8234-123456789abc';
const _accountId = '87654321-4321-4321-8321-123456789abc';
const _claimed = '{"type":"claimed"}\n';
const _pending = '{"type":"pending"}\n';
const _paired = '{"type":"paired","session_id":"$_id","account_id":"$_accountId","stored":true}\n';
const _tick = Duration(seconds: 1);

ConnectInvite _invite(int lifetime) => ConnectInvite.fromJson({
  'v': 1,
  'server_id': _id,
  'invite_id': _id,
  'secret': 'A' * 43,
  'fingerprint': 'B' * 42 + 'A',
  'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + lifetime,
  'direct_url': 'https://example.test',
  'remote': false,
  'push': true,
}, now: DateTime.fromMillisecondsSinceEpoch(0));

class _Peer {
  final socket = _Socket();
  final input = StreamController<Uint8List>();
  final events = <String>[];
  int opened = 0;
  int closed = 0;
  final gate = Completer<void>();
  final acceptance = Completer<bool>();
  final requests = <(String, String)>[];
  int forgotten = 0;

  Future<void> reachAcceptance(WidgetTester tester) async {
    await tester.pump();
    send(_claimed);
    await tester.pump();
    await tester.pump(_tick);
    send(_paired);
    await tester.pump();
    expect(requests, [(_id, _accountId)]);
    expect(closed, 0);
  }

  late final client = ConnectPairClient(
    open: (socket, invite, timeout) async {
      opened++;
      await gate.future;
      return (
        deviceFingerprint: 'local',
        plaintext: input.stream,
        write: (Uint8List bytes) {
          final line = utf8.decode(bytes);
          events.add(
            line == connectClaimFrame(invite, '폰')
                ? 'claim'
                : line == connectPollFrame()
                ? 'poll'
                : 'invalid',
          );
        },
        acceptStored: (session, account) {
          requests.add((session, account));
          return acceptance.future;
        },
        forgetAccepted: () async {
          forgotten++;
        },
        close: () {
          closed++;
        },
      );
    },
  );
  Future<ConnectPairResponse> start({bool hold = false, int lifetime = 60}) {
    if (!hold) gate.complete();
    return client.pair(socket: socket, invite: _invite(lifetime), name: '폰', onClaimed: events.add);
  }

  void send(String line) => input.add(utf8.encode(line));
}

void main() {
  test('paired requires exactly one valid account ID', () {
    for (final line in [
      _paired.replaceFirst('"account_id":"$_accountId",', ''),
      _paired.replaceFirst(_accountId, 'invalid'),
      _paired.replaceFirst('"stored":', '"account_id":"$_id","stored":'),
    ]) {
      expect(() => ConnectPairResponse.parse(line), throwsFormatException);
    }
  });

  testWidgets('one connection, fragmented claim acknowledgement, pending then paired', (tester) async {
    final peer = _Peer();
    final result = peer.start();
    await tester.pump();
    for (final byte in utf8.encode(_claimed)) {
      peer.input.add(Uint8List.fromList([byte]));
    }
    await tester.pump();
    expect(peer.events, ['claim', 'local']);
    await tester.pump(_tick);
    peer.send(_pending);
    await tester.pump();
    await tester.pump(_tick);
    peer.send(_paired);
    peer.send(_paired);
    await tester.pump();
    expect(peer.requests, [(_id, _accountId)]);
    expect(peer.closed, 0);
    peer.acceptance.complete(true);
    await tester.pump();
    final reply = await result;
    peer.client.cancel();
    expect(peer.forgotten, 0);
    expect(reply.state, ConnectPairState.paired);
    expect(reply.sessionId, _id);
    expect(reply.accountId, _accountId);
    expect(reply.toString(), isNot(contains(_accountId)));
    expect(reply.stored, isTrue);
    expect(reply.toString(), isNot(contains(_id)));
    expect(peer.events, ['claim', 'local', 'poll', 'poll']);
    expect(peer.opened, 1);
    expect(peer.closed, 1);
    expect(peer.input.hasListener, isFalse);
  });

  testWidgets('peer EOF after paired does not preempt local acceptance', (tester) async {
    final peer = _Peer();
    final result = peer.start();
    await peer.reachAcceptance(tester);
    unawaited(peer.input.close());
    await tester.pump();
    peer.acceptance.complete(true);
    await tester.pump();
    expect((await result).sessionId, _id);
    expect(peer.closed, 1);
    expect(peer.forgotten, 0);
  });

  for (final reason in [ConnectPairFailure.cancelled, ConnectPairFailure.timeout]) {
    testWidgets('late acceptance after $reason is undone exactly once', (tester) async {
      final peer = _Peer();
      final check = expectLater(peer.start(), throwsA(reason));
      await peer.reachAcceptance(tester);
      if (reason == ConnectPairFailure.timeout) {
        await tester.pump(const Duration(seconds: 10));
      } else {
        peer.client.cancel();
      }
      await check;
      expect(peer.closed, 1);
      expect(peer.forgotten, 0);
      peer.acceptance.complete(true);
      peer.client.cancel();
      await tester.pump();
      expect(peer.closed, 1);
      expect(peer.forgotten, 1);
    });
  }

  for (final error in [false, true]) {
    testWidgets('no handoff on native ${error ? "error" : "refusal"}', (tester) async {
      final peer = _Peer();
      final check = expectLater(
        peer.start(),
        throwsA(error ? ConnectPairFailure.transport : ConnectPairFailure.rejected),
      );
      await peer.reachAcceptance(tester);
      if (error) {
        peer.acceptance.completeError(StateError('private diagnostics'));
      } else {
        peer.acceptance.complete(false);
      }
      await tester.pump();
      await check;
      expect(peer.closed, 1);
      expect(peer.forgotten, 0);
    });
  }

  final token = 'a' * 64;
  final raw = _paired.replaceFirst('"stored":true', '"token":"$token"');
  final mixed = _paired.replaceFirst('}', ',"token":"$token"}');
  test('raw credentials never appear in parser errors', () {
    for (final line in [raw, mixed, raw.substring(0, raw.length - 2)]) {
      expect(
        () => ConnectPairResponse.parse(line),
        throwsA(
          isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having((e) => e.toString(), 'message', isNot(contains(token))),
        ),
      );
    }
  });

  for (final entry in {
    'missing stored': _paired.replaceFirst(',"stored":true', ''),
    'not stored': _paired.replaceFirst('true', 'false'),
    'string stored': _paired.replaceFirst('true', '"true"'),
    'duplicate stored': _paired.replaceFirst('true', 'false,"stored":true'),
    'raw token': raw,
    'token alongside stored': mixed,
  }.entries) {
    testWidgets('reject after poll: ${entry.key}', (tester) async {
      final peer = _Peer();
      final check = expectLater(peer.start(), throwsA(ConnectPairFailure.protocol));
      await tester.pump();
      peer.send(_claimed);
      await tester.pump();
      await tester.pump(_tick);
      peer.send(entry.value);
      await tester.pump();
      expect(peer.closed, 1);
      expect(peer.input.hasListener, isFalse);
      expect(peer.events, ['claim', 'local', 'poll']);
      await check;
    });
  }

  for (final failure in [
    'early pending',
    'early paired',
    'multiple',
    'trailing',
    'duplicate',
    'unsolicited',
    'oversize',
    'utf8',
    'rejected',
    'transport',
    'eof',
  ]) {
    testWidgets('terminal: $failure', (tester) async {
      final peer = _Peer();
      final expected = switch (failure) {
        'rejected' => ConnectPairFailure.rejected,
        'transport' || 'eof' => ConnectPairFailure.transport,
        _ => ConnectPairFailure.protocol,
      };
      final check = expectLater(peer.start(), throwsA(expected));
      await tester.pump();
      switch (failure) {
        case 'early pending':
          peer.send(_pending);
        case 'early paired':
          peer.send(_paired);
        case 'multiple':
          peer.send(_claimed + _claimed);
        case 'trailing':
          peer.send('$_claimed{');
        case 'duplicate':
          peer.send(_claimed);
          await tester.pump();
          await tester.pump(_tick);
          peer.send(_claimed);
        case 'unsolicited':
          peer.send(_claimed);
          peer.send(_paired);
        case 'oversize':
          peer.send(' ' * (connectPairFrameBytes - 1));
          peer.send(' ');
        case 'utf8':
          peer.input.add(Uint8List.fromList([255, 10]));
        case 'rejected':
          peer.send('{"type":"error"}\n');
        case 'transport':
          peer.input.addError(StateError('synthetic failure'));
        case 'eof':
          peer.send('{');
          unawaited(peer.input.close());
      }
      await tester.pump();
      await check;
      expect(peer.closed, 1);
      expect(peer.input.hasListener, isFalse);
    });
  }

  testWidgets('cancel during handshake closes late TLS without claim', (tester) async {
    final peer = _Peer();
    final check = expectLater(peer.start(hold: true), throwsA(ConnectPairFailure.cancelled));
    peer.client.cancel();
    peer.client.cancel();
    peer.gate.complete();
    await tester.pump();
    await check;
    expect(peer.socket.closed, 1);
    expect(peer.closed, 1);
    expect(peer.events, isEmpty);
  });

  for (final reason in [
    ConnectPairFailure.cancelled,
    ConnectPairFailure.expired,
    ConnectPairFailure.timeout,
  ]) {
    testWidgets('stop on $reason', (tester) async {
      final peer = _Peer();
      final check = expectLater(
        peer.start(lifetime: reason == ConnectPairFailure.expired ? 3 : 60),
        throwsA(reason),
      );
      await tester.pump();
      if (reason == ConnectPairFailure.cancelled) {
        peer.send(_claimed);
        await tester.pump();
        peer.client.cancel();
      } else {
        await tester.pump(_tick);
        peer.send('{');
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 9));
      await check;
      expect(peer.closed, 1);
      expect(peer.events, isNot(contains('poll')));
    });
  }
}
