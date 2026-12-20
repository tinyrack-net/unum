import 'dart:async';

import 'package:flutter/scheduler.dart';

/// Batch socket bursts at a frame boundary. Only schedule work while data
/// is pending. Structural events drain synchronously before changing rows.
class ReplyFrameBuffer {
  ReplyFrameBuffer(this.emit);
  final void Function(String) emit;
  final _pending = StringBuffer();
  int? _frame;
  Timer? _wake;
  final _sincePaint = Stopwatch();

  void add(String text, {required int length, required bool reading}) {
    if (text.isEmpty) return;
    _pending.write(text);
    if (_wake != null || _frame != null) return;
    // Do not request empty frames between updates. A recycled row has no
    // listener, so while reading history even the display tick is optional.
    if (reading) {
      _wake = Timer(const Duration(milliseconds: 64), () {
        _wake = null;
        _drain();
      });
      return;
    }
    final interval = length > 8192 ? const Duration(milliseconds: 40) : const Duration(milliseconds: 24);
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

  void flush() {
    _cancel();
    _drain();
  }

  void _cancel() {
    if (_frame case final id?) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _frame = null;
    _wake?.cancel();
    _wake = null;
    _sincePaint.stop();
  }

  void dispose() {
    _cancel();
    _pending.clear();
  }
}
