// Run the Windows bundle built with -t integration_test/windows_tray.dart.
// Use the real scheduler: widget-test pumps would force frames even when hidden.
import 'dart:async';
import 'dart:io';

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart' as wm;

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  var frames = 0;
  binding.addPersistentFrameCallback((_) => frames++);
  runApp(const ColoredBox(color: Color(0xff404040)));
  final ticker = Ticker((_) {})..start();
  try {
    await binding.endOfFrame;
    final window = wm.WindowManager.instance.getCurrent()!;
    for (var i = 0; i < 2; i++) {
      await waitFor(() => window.isVisible && frames > 2);
      window.hide();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final before = frames;
      await Future<void>.delayed(const Duration(seconds: 2));
      stdout.writeln('hidden: ${binding.lifecycleState}, frames in 2s: ${frames - before}');
      if (window.isVisible || binding.lifecycleState != AppLifecycleState.hidden || frames != before) {
        throw StateError('Rendering did not stop in the tray');
      }
      window.show();
      window.focus();
      await waitFor(() => window.isVisible && frames > before + 2);
    }
    stdout.writeln('ok tray: animation resumed twice');
  } catch (error, stack) {
    stdout.writeln('FAIL $error\n$stack');
    exitCode = 1;
  } finally {
    ticker.dispose();
    await stdout.flush();
    exit(exitCode);
  }
}

Future<void> waitFor(bool Function() ready) async {
  final elapsed = Stopwatch()..start();
  while (!ready()) {
    if (elapsed.elapsed > const Duration(seconds: 5)) throw TimeoutException('Window did not render');
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}
