import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/command_lane.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/resource_actions.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Host extends StatefulWidget {
  const _Host();
  @override
  State<_Host> createState() => _Reads();
}

class _Reads extends State<_Host> with CommandLane, ResourceActions {
  @override
  final session = AppSession.demo();
  String? value;
  Future<void> fetch(Completer<String> result) =>
      refreshParts((version) => readPart(version, () => result.future, (s) => value = s));
  @override
  void dispose() {
    session.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _Form extends StatefulWidget {
  const _Form();
  @override
  State<_Form> createState() => _Writes();
}

class _Writes extends State<_Form> with CommandLane, SettingsAsyncAction {
  @override
  final actionSession = AppSession.demo();
  @override
  void dispose() {
    actionSession.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void main() {
  testWidgets('superseded success and failure cannot replace newer section data', (t) async {
    await t.pumpWidget(const _Host());
    final s = t.state<_Reads>(find.byType(_Host));
    final first = Completer<String>(), second = Completer<String>(), third = Completer<String>();
    final futures = [s.fetch(first), s.fetch(second), s.fetch(third)];
    first.complete('stale');
    await t.pump();
    expect(s.refreshing, isTrue);
    expect(s.value, isNull);
    third.complete('fresh');
    await t.pump();
    expect(s.refreshing, isFalse);
    second.completeError(const ApiException(500, 'late failure'));
    await Future.wait(futures);
    expect(s.value, 'fresh');
    expect(s.error, isNull);
  });
  testWidgets('a failed refresh keeps cached data and cannot acknowledge another command', (t) async {
    await t.pumpWidget(const _Host());
    final s = t.state<_Reads>(find.byType(_Host));
    s.value = 'cached';
    await s.fetch(Completer<String>()..completeError(const ApiException(503, 'offline')));
    expect(s.value, 'cached');
    expect(s.readFailed, isTrue);
    expect(await s.writeResource('one', () async => throw const ApiException(409, 'conflict')), isFalse);
    await s.fetch(Completer<String>()..complete('reload'));
    expect(s.readFailed, isFalse);
    expect(s.error, 'conflict');
    await s.writeResource('two', () async {});
    expect(s.error, 'conflict');
    await s.writeResource('one', () async {});
    expect(s.error, isNull);
  });
  testWidgets('never repeat writes after read failure or uncertain write', (t) async {
    await t.pumpWidget(const _Form());
    final s = t.state<_Writes>(find.byType(_Form));
    var reads = 0, writes = 0;
    Future<void> read() async {
      if (++reads == 1) throw const ApiException(503, 'offline');
    }

    await s.runThenRead(() async {
      writes++;
    }, read);
    final retry = s.retryRead!;
    retry();
    retry();
    await t.pump();
    retry();
    await t.pump();
    expect((writes, reads), (1, 2));
    expect(s.error, isNull);
    await s.runThenRead(() async {
      writes++;
      throw const ApiException(503, 'outcome unknown');
    }, read);
    retry();
    await t.pump();
    expect(s.retryRead, isNull);
    expect(s.error, 'outcome unknown');
    expect((writes, reads), (2, 2));
  });
}
