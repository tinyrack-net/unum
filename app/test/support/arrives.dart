import 'package:flutter_test/flutter_test.dart';

/// Waits for real I/O. A loaded host can suspend the whole test process for
/// several seconds, and expired timers run before the I/O that queued up
/// meanwhile. Keep this limit well above such a stall, but below the 30 s test
/// timeout so that a real hang names the step and the line that waited.
Future<T> arrives<T>(Future<T> event, String what, {Duration limit = const Duration(seconds: 20)}) {
  final caller = StackTrace.current;
  return event.timeout(
    limit,
    onTimeout: () => Error.throwWithStackTrace(TestFailure('No $what within ${limit.inSeconds} s'), caller),
  );
}
