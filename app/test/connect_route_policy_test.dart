import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/route_policy.dart';

class Dial {
  final waits = <Completer<String>>[];
  int cancelled = 0;
  ({Future<String> done, void Function() cancel}) call() {
    final gate = Completer<String>();
    waits.add(gate);
    return (
      done: gate.future,
      cancel: () {
        cancelled++;
      },
    );
  }
}

void main() {
  late Dial direct, relay;
  late List<String> closed;
  late int rejected;
  RoutePolicy<String> policy({bool consent = true, bool hasDirect = true}) => RoutePolicy<String>(
    direct: hasDirect ? direct.call : null,
    relay: relay.call,
    relayConsent: consent,
    classify: (error) => error as RouteFailure,
    close: closed.add,
    onRejected: () {
      rejected++;
    },
  );
  setUp(() {
    direct = Dial();
    relay = Dial();
    closed = [];
    rejected = 0;
  });
  test('no route without explicit relay consent', () {
    expect(() => policy(consent: false, hasDirect: false), throwsArgumentError);
  });
  testWidgets('direct failure never contacts a relay without consent', (tester) async {
    final p = policy(consent: false)..connect();
    direct.waits.single.completeError(RouteFailure.transient);
    await tester.pump();
    expect(relay.waits, isEmpty);
    expect(p.retryScheduled, isFalse);
    p.cancel();
  });
  testWidgets('relay-only invitation retries only that route', (tester) async {
    final p = policy(hasDirect: false)..connect();
    relay.waits.single.completeError(RouteFailure.transient);
    await tester.pump();
    expect(p.retryScheduled, isTrue);
    await tester.pump(const Duration(seconds: 1));
    relay.waits.last.complete('remote');
    await tester.pump();
    expect(p.current?.route, ConnectRoute.relay);
    p.disconnected('remote', RouteFailure.transient);
    await tester.pump(const Duration(seconds: 1));
    expect(relay.waits.length, 3);
    expect(direct.waits, isEmpty);
    p.cancel();
  });
  testWidgets('network recovery wakes a waiting relay without overlapping joins', (tester) async {
    final p = policy(hasDirect: false)..connect();
    p.networkChanged();
    expect(relay.waits, hasLength(1));
    relay.waits.single.complete('first');
    await tester.pump();
    p.networkChanged();
    expect(relay.waits, hasLength(1));
    p.disconnected('first', RouteFailure.transient);
    expect(p.retryScheduled, isTrue);
    p.networkChanged();
    p.networkChanged();
    expect(relay.waits, hasLength(2));
    expect(p.retryScheduled, isFalse);
    relay.waits.last.complete('second');
    await tester.pump(const Duration(seconds: 35));
    expect(p.current?.session, 'second');
    expect(relay.waits, hasLength(2));
    expect(direct.waits, isEmpty);
    p.cancel();
  });
  testWidgets('failed direct probe keeps the active relay without duplicate dial', (tester) async {
    final p = policy()..connect();
    direct.waits.single.completeError(RouteFailure.transient);
    await tester.pump();
    relay.waits.single.complete('remote');
    await tester.pump();
    p.networkChanged();
    direct.waits.last.completeError(RouteFailure.transient);
    await tester.pump();
    expect(p.current?.session, 'remote');
    expect(relay.waits.length, 1);
    expect(closed, isEmpty);
    p.networkChanged();
    direct.waits.last.complete('lan');
    await tester.pump();
    expect(closed, ['remote']);
    p.disconnected('remote', RouteFailure.rejected);
    expect(p.current?.session, 'lan');
    expect(rejected, 0);
    p.cancel();
  });
  testWidgets('explicit rejection stops fallback and retries', (tester) async {
    final p = policy()..connect();
    direct.waits.single.completeError(RouteFailure.rejected);
    await tester.pump();
    p.networkChanged();
    p.connect();
    expect(rejected, 1);
    expect(direct.waits.length, 1);
    expect(relay.waits, isEmpty);
    expect(p.retryScheduled, isFalse);
  });
  testWidgets('cancel closes a late session once', (tester) async {
    final p = policy()..connect();
    p.cancel();
    p.cancel();
    direct.waits.single.complete('late');
    await tester.pump();
    expect(direct.cancelled, 1);
    expect(closed, ['late']);
    expect(p.current, isNull);
  });
  testWidgets('route is replaced only after the account is verified', (tester) async {
    final gate = Completer<bool>();
    final p = RoutePolicy<String>(
      direct: direct.call,
      relay: relay.call,
      relayConsent: true,
      classify: (e) => e as RouteFailure,
      close: closed.add,
      onRejected: () {},
      beforePromote: (session, current) async => session == 'good' || await gate.future,
    )..connect();
    direct.waits.single.complete('good');
    await tester.pump();
    p.networkChanged();
    direct.waits.last.complete('unverified');
    await tester.pump();
    expect(p.current?.session, 'good');
    gate.complete(false);
    await tester.pump();
    expect(p.current?.session, 'good');
    expect(closed, ['unverified']);
    p.cancel();
  });
  testWidgets('cancellation during account validation cannot promote a stale connection', (tester) async {
    final gate = Completer<bool>();
    late bool Function() current;
    final p = RoutePolicy<String>(
      direct: direct.call,
      classify: (e) => e as RouteFailure,
      close: closed.add,
      onRejected: () {},
      beforePromote: (_, valid) {
        current = valid;
        return gate.future;
      },
    )..connect();
    direct.waits.single.complete('late');
    await tester.pump();
    expect(current(), isTrue);
    p.cancel();
    gate.complete(true);
    await tester.pump();
    expect(current(), isFalse);
    expect(p.current, isNull);
    expect(closed, ['late']);
  });
}
