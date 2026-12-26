import 'dart:async';

import 'package:flutter/scheduler.dart';

/// Batch socket bursts at a frame boundary. Only schedule work while data
/// is pending. Structural events drain synchronously before changing rows.
class ReplyFrameBuffer {
  /// Tests pass a stopwatch on the same clock as their timers and frames.
  ReplyFrameBuffer(this.emit, {Stopwatch? sincePaint}) : _sincePaint = sincePaint ?? Stopwatch();
  final void Function(String) emit;
  final _pending = StringBuffer();
  int? _frame;
  Timer? _wake;
  final Stopwatch _sincePaint;

  // Wheel events can each start and end a scroll in a single frame. Wait for
  // a quiet interval instead of relying on ScrollEndNotification. A long
  // gesture still gets periodic snapshots; structural events flush as usual.
  Timer? _quiet;
  static const _idle = Duration(milliseconds: 180);

  void readingScroll() {
    _quiet?.cancel();
    _quiet = Timer(_idle, () {
      _quiet = null;
      flush();
    });
    if (_pending.isNotEmpty) _defer();
  }

  Timer? _deadline;
  void _defer() {
    if (_deadline != null) return;
    _cancel();
    _deadline = Timer(const Duration(seconds: 1), () {
      _deadline = null;
      _drain();
    });
  }

  void add(String text, {required int length, required bool reading}) {
    if (text.isEmpty) return;
    _pending.write(text);
    if (_quiet != null && reading) {
      _defer();
      return;
    }
    if (_wake != null || _frame != null) return;
    // Do not request empty frames between updates. A recycled row has no
    // listener, so while reading history even the display tick is optional.
    final interval = switch (length + _pending.length) {
      > 65536 => const Duration(milliseconds: 160),
      > 16384 => const Duration(milliseconds: 96),
      > 8192 => const Duration(milliseconds: 56),
      _ => const Duration(milliseconds: 24),
    };
    if (reading) {
      final delay = length > 65536 ? interval : const Duration(milliseconds: 64);
      _wake = Timer(delay, () {
        _wake = null;
        _drain();
      });
      return;
    }
    final wait = interval - _sincePaint.elapsed;
    if (_sincePaint.isRunning && wait > Duration.zero) {
      _wake = Timer(wait, _requestFrame);
    } else {
      _requestFrame();
    }
  }

  void _requestFrame() {
    _wake = null;
    _frame = SchedulerBinding.instance.scheduleFrameCallback((_) {
      _frame = null;
      _sincePaint
        ..reset()
        ..start();
      _drain();
    });
  }

  void _drain() {
    if (_pending.isEmpty) return;
    final text = _pending.toString();
    _pending.clear();
    emit(text);
  }

  void resumeFollowing() {
    if (_quiet == null) return;
    _quiet?.cancel();
    _quiet = null;
    flush();
  }

  void flush() {
    _cancel();
    _drain();
  }

  void _cancel() {
    _deadline?.cancel();
    _deadline = null;
    if (_frame case final id?) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _frame = null;
    _wake?.cancel();
    _wake = null;
    _sincePaint.stop();
  }

  void dispose() {
    _quiet?.cancel();
    _cancel();
    _pending.clear();
  }
}
