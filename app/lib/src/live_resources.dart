import 'dart:async';

import 'package:flutter/widgets.dart';

import 'core_client.dart';
import 'resource_sync.dart';
import 'session.dart';

/// Busy editors and failed reads keep their pending change until safe to apply.
class RetryResource implements Exception {
  const RetryResource();
}

/// Each mounted consumer acknowledges its own reads. A slow or dirty editor
/// must not delay the sidebar, another screen, or the same list in another pane.
mixin LiveResources<T extends StatefulWidget> on State<T> {
  VoidCallback? _unsubscribe;

  VoidCallback watchResources(
    AppSession session,
    Set<String> keys,
    Future<void> Function() read, {
    bool initialRead = false,
  }) {
    _unsubscribe?.call();
    final resources = session.activity.resources;
    final stream = resources.changes;
    var pending = false, running = false, closed = false;
    var failures = 0;
    Timer? timer;
    void schedule({bool immediate = false}) {
      if (closed || running || timer != null || !pending) return;
      final delay = failures == 0 ? const Duration(milliseconds: 120) : retryDelay(failures - 1);
      timer = Timer(immediate ? Duration.zero : delay, () async {
        timer = null;
        if (!mounted || closed) return;
        running = true;
        pending = false;
        try {
          await read();
          failures = 0;
        } on Exception catch (e) {
          if (!closed && e is ApiException && e.unauthorized) await session.unauthorized();
          if (e is! ApiException || e.connectionFailure || e.status == 429) {
            pending = true;
            failures++;
          }
        } finally {
          running = false;
          schedule();
        }
      });
    }

    // Revalidate visible screens even with unchanged versions: their initial
    // read may have failed while offline, before they had a watermark.
    void queue() {
      pending = true;
      // Wake a backed-off read promptly but never postpone an existing
      // coalescing window: a busy feed must not starve this consumer.
      if (failures > 0) {
        timer?.cancel();
        timer = null;
        failures = 0;
      }
      schedule();
    }

    void changed() {
      if (keys.any(stream.value.contains)) queue();
    }

    // An initial read must participate in the same retry and invalidation
    // sequence as refreshes, even when no further change event arrives.
    if (initialRead) {
      pending = true;
      schedule(immediate: true);
    }
    stream.addListener(changed);
    resources.reconnected.addListener(queue);
    _unsubscribe = () {
      closed = true;
      timer?.cancel();
      stream.removeListener(changed);
      resources.reconnected.removeListener(queue);
    };
    return queue;
  }

  @override
  void dispose() {
    _unsubscribe?.call();
    super.dispose();
  }
}
