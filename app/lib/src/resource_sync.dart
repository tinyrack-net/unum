import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'core_client.dart';

/// Capture a lower bound before issuing fresh reads. A higher watermark
/// arriving during a read must never be acknowledged by that read.
typedef ReloadLists = Future<bool> Function(bool projects, bool conversations, bool Function() current);

Duration retryDelay(int attempt) =>
    Duration(milliseconds: min(30000, (1000 << attempt.clamp(0, 5)) + Random().nextInt(400)));

class ResourceSync {
  ReloadLists? reload;
  final reconnected = ValueNotifier<int>(0);
  final changes = ValueNotifier<Set<String>>(const {});
  void Function(Set<String>)? invalidate;
  ResourceVersions? _seen;
  ({String instanceId, int projects, int conversations})? _target, _applied;
  Timer? _timer;
  int _generation = 0, _failures = 0;
  bool _loading = false;
  // Only a versioned snapshot on this connection establishes a baseline.
  bool get hasBaseline => _target != null;
  void Function()? onBaseline;
  bool get caughtUp => _target != null && _target == _applied;

  void disconnect({bool reset = false}) {
    _generation++;
    _loading = false;
    _timer?.cancel();
    _timer = null;
    _target = null;
    _failures = 0;
    if (reset) {
      _applied = null;
      _seen = null;
    }
  }

  void observe(ResourceVersions next, {String? fileConversation}) {
    final reconnect = _target == null && _seen != null;
    final previous = _seen;
    final restarted = previous?.instanceId != next.instanceId;
    if (previous != null && restarted) disconnect(reset: true);
    final latest = _seen = restarted ? next : previous!.merge(next);
    final dirty = <String>{
      if (restarted || previous?.projects != latest.projects) 'projects',
      if (restarted || previous?.conversations != latest.conversations) 'conversations',
      for (final entry in latest.collections.entries)
        if (restarted || previous?.collections[entry.key] != entry.value) entry.key,
    };
    // A single publication affects one gallery. A missed event, deletion,
    // legacy server, or restart must invalidate all cached conversations.
    if (dirty.contains('files')) {
      final before = previous?.collections['files'];
      final scoped =
          !restarted &&
          !reconnect &&
          fileConversation != null &&
          before != null &&
          latest.collections['files'] == before + 1;
      dirty.add(scoped ? 'gallery:$fileConversation' : 'gallery');
    }
    _target = (instanceId: latest.instanceId, projects: latest.projects, conversations: latest.conversations);
    if (restarted || reconnect) onBaseline?.call();
    if (dirty.isNotEmpty) {
      if (previous != null) invalidate?.call(dirty);
      changes.value = dirty;
    }
    if (reconnect) reconnected.value++;
    _schedule();
  }

  void _schedule() {
    if (_target == null || caughtUp || _loading || _timer != null || reload == null) return;
    _timer = Timer(_failures == 0 ? const Duration(milliseconds: 120) : retryDelay(_failures - 1), _run);
  }

  Future<void> _run() async {
    _timer = null;
    _loading = true;
    final goal = _target!;
    final previous = _applied;
    final all = previous?.instanceId != goal.instanceId;
    final generation = _generation;
    bool current() => generation == _generation;
    var ok = false;
    try {
      ok = await reload!(
        all || previous?.projects != goal.projects,
        all || previous?.conversations != goal.conversations,
        current,
      );
    } finally {
      if (current()) {
        _loading = false;
        if (ok) {
          _applied = goal;
          _failures = 0;
        } else {
          _failures++;
        }
        _schedule();
      }
    }
  }
}
