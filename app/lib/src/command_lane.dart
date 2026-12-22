import 'package:flutter/widgets.dart';

/// One synchronous admission per stable resource key and owning State.
/// The default key is for whole-page operations. Named keys are independent,
/// not children of a global lock. Never key a command by credential contents.
mixin CommandLane<T extends StatefulWidget> on State<T> {
  final _activeCommands = <Object?>{};
  final _prompting = <Object?>{};

  /// Reserve the same key while waiting for a prompt without indicating I/O.
  bool commandRunning([Object? key]) => _activeCommands.contains(key) && !_prompting.contains(key);
  bool get commandBusy => _activeCommands.isNotEmpty;
  bool commandActive(Object key) => _activeCommands.contains(key);

  /// False means rejected, not failed. Never queue, retain or replay a task.
  /// Exceptions propagate to the domain after releasing the lane. UI hooks
  /// run inside setState, with the new busy state already observable.
  Future<bool> runCommand(
    Future<void> Function() task, {
    Object? key,
    Future<bool> Function()? confirm,
    VoidCallback? onStart,
    VoidCallback? onFinish,
  }) async {
    if (!mounted || !_activeCommands.add(key)) return false;
    var started = false;
    try {
      if (confirm != null) {
        setState(() => _prompting.add(key));
        if (!await confirm() || !mounted) return false;
        _prompting.remove(key);
      }
      started = true;
      setState(() => onStart?.call());
      await task();
      return true;
    } finally {
      _prompting.remove(key);
      _activeCommands.remove(key);
      if (mounted) {
        setState(() {
          if (started) onFinish?.call();
        });
      }
    }
  }
}
