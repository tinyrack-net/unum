import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/command_lane.dart';

class _Host extends StatefulWidget {
  const _Host();

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> with CommandLane<_Host> {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Future<_HostState> _mount(WidgetTester tester) async {
  await tester.pumpWidget(const _Host());
  return tester.state<_HostState>(find.byType(_Host));
}

void main() {
  testWidgets('same-turn duplicates are rejected, not queued; keys are independent', (tester) async {
    final lane = await _mount(tester);
    final page = Completer<void>();
    final row = Completer<void>();
    final calls = <String>[];
    final first = lane.runCommand(() {
      calls.add('page');
      return page.future;
    });
    final duplicate = lane.runCommand(() async {
      calls.add('duplicate');
    });
    final second = lane.runCommand(() {
      calls.add('row');
      return row.future;
    }, key: 'a');
    expect(calls, ['page', 'row']);
    expect(lane.commandRunning(), isTrue);
    expect(lane.commandRunning('a'), isTrue);
    expect(await duplicate, isFalse);
    expect(await lane.runCommand(() async {}, key: 'b'), isTrue);
    page.complete();
    expect(await first, isTrue);
    expect(lane.commandRunning(), isFalse);
    expect(lane.commandBusy, isTrue);
    expect(lane.commandRunning('a'), isTrue);
    row.complete();
    expect(await second, isTrue);
    expect(lane.commandBusy, isFalse);
    expect(calls, ['page', 'row']);
  });

  testWidgets('confirmation reserves the key but only the task is running', (tester) async {
    final lane = await _mount(tester);
    final answer = Completer<bool>();
    final work = Completer<void>();
    final events = <String>[];
    final result = lane.runCommand(
      () {
        events.add('task');
        return work.future;
      },
      key: 'a',
      confirm: () => answer.future,
      onStart: () => events.add('start:${lane.commandRunning('a')}'),
      onFinish: () => events.add('finish:${lane.commandBusy}'),
    );
    expect(lane.commandBusy, isTrue);
    expect(lane.commandActive('a'), isTrue);
    expect(lane.commandRunning('a'), isFalse);
    expect(
      await lane.runCommand(
        () async {
          events.add('duplicate');
        },
        key: 'a',
        confirm: () async {
          events.add('prompt');
          return true;
        },
        onFinish: () => events.add('duplicate finish'),
      ),
      isFalse,
    );
    expect(events, isEmpty);
    answer.complete(true);
    await tester.pump();
    expect(events, ['start:true', 'task']);
    expect(lane.commandRunning('a'), isTrue);
    expect(await lane.runCommand(() async {}, key: 'a'), isFalse);
    work.complete();
    expect(await result, isTrue);
    expect(events, ['start:true', 'task', 'finish:false']);
  });

  for (final throws in [false, true]) {
    testWidgets('prompt ${throws ? 'failure' : 'cancellation'} releases reservation without hooks', (
      tester,
    ) async {
      final lane = await _mount(tester);
      final error = StateError('prompt');
      final events = <String>[];
      final result = lane.runCommand(
        () async {
          events.add('task');
        },
        key: 'a',
        confirm: () async {
          if (throws) throw error;
          return false;
        },
        onStart: () => events.add('start'),
        onFinish: () => events.add('finish'),
      );
      if (throws) {
        await expectLater(result, throwsA(same(error)));
      } else {
        expect(await result, isFalse);
      }
      expect(events, isEmpty);
      expect(lane.commandBusy, isFalse);
      expect(
        await lane.runCommand(() async {
          expect(lane.commandRunning('a'), isTrue);
        }, key: 'a'),
        isTrue,
      );
    });
  }

  testWidgets('failed attempt finishes once after release and propagates the error', (tester) async {
    final lane = await _mount(tester);
    final error = StateError('task');
    final events = <String>[];
    await expectLater(
      lane.runCommand(
        () async {
          throw error;
        },
        onStart: () => events.add('start:${lane.commandBusy}'),
        onFinish: () => events.add('finish:${lane.commandBusy}'),
      ),
      throwsA(same(error)),
    );
    expect(events, ['start:true', 'finish:false']);
    expect(await lane.runCommand(() async {}), isTrue);
  });

  testWidgets('dispose during confirmation prevents the task and hooks', (tester) async {
    final lane = await _mount(tester);
    final answer = Completer<bool>();
    final events = <String>[];
    final result = lane.runCommand(
      () async {
        events.add('task');
      },
      confirm: () => answer.future,
      onStart: () => events.add('start'),
      onFinish: () => events.add('finish'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    answer.complete(true);
    expect(await result, isFalse);
    expect(lane.commandBusy, isFalse);
    expect(
      await lane.runCommand(() async {
        events.add('late');
      }),
      isFalse,
    );
    expect(events, isEmpty);
  });

  testWidgets('dispose during work preserves the result without a UI finish hook', (tester) async {
    final lane = await _mount(tester);
    final work = Completer<void>();
    final events = <String>[];
    final result = lane.runCommand(
      () => work.future,
      onStart: () => events.add('start'),
      onFinish: () => events.add('finish'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    work.complete();
    expect(await result, isTrue);
    expect(lane.commandBusy, isFalse);
    expect(events, ['start']);
  });
}
