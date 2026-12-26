part of 'chat_page.dart';

sealed class _Item {
  // The server never stores local notices, command feedback or blank streams.
  bool get stored => switch (this) {
    _CommandItem() || _NoticeItem() => false,
    _ErrorItem(:final turnFailed) => turnFailed,
    _AssistantItem(:final fresh, :final visible) => !fresh || visible,
    _ => true,
  };
}

extension _RawEntries on Iterable<_Item> {
  int get storedCount => where((row) => row.stored).length;
}

// A delegated task is not a user turn: no retry, answer footer or empty-answer notice.
class _TaskItem extends _Item {
  _TaskItem(this.text);
  final String text;
}

class _UserItem extends _Item {
  _UserItem(this.text, this.files);
  final List<ChatAttachment> files;
  final String text;
}

class _AssistantItem extends _Item {
  _AssistantItem(String initial, {this.identity, this.report, this.fresh = false})
    : live = ValueNotifier(initial);
  bool fresh;
  final Key? identity;
  // An inspector may lead with its finished report before historical steps.
  final bool? report;
  final ValueNotifier<String> live;
  String get text => live.value;
  bool get visible => _visible ??= text.trim().isNotEmpty;
  bool? _visible;
  set text(String value) {
    if (_visible != true) _visible = null;
    live.value = value;
  }
}

class _ThoughtItem extends _Item {
  _ThoughtItem(this.seconds);
  final int seconds;
}

class _SummaryItem extends _Item {
  _SummaryItem(this.id, String initial, {this.checkpoint}) : live = ValueNotifier(initial);
  final Checkpoint? checkpoint;
  factory _SummaryItem.compacted(Checkpoint cp) =>
      _SummaryItem('compact-${cp.coveredUntil}', cp.summary, checkpoint: cp);
  final String id;
  // Reasoning can stream for minutes. Update only an open row, not the page.
  final ValueNotifier<String> live;
  String get text => live.value;
  set text(String value) => live.value = value;
  bool open = false;
}

class _RunItem extends _Item {
  _RunItem(this.run);
  SubagentRun run;
  bool open = false;
}

/// Presentation only: the steps of a finished reply behind one line. Never
/// part of the stored rows, so cursors and turn counts do not see it.
class _WorkItem extends _Item {
  List<_Item> steps = const [];
  bool open = false;
}

class _ToolDisclosure {
  bool? groupOpen;
  bool? detailsOpen;

  bool get expanded => groupOpen ?? detailsOpen ?? false;
  // The live one-call group becomes a standalone row when the reply starts.
  bool get standaloneOpen => expanded && (detailsOpen ?? true);
}

class _ToolItem extends _Item {
  _ToolItem(this.id, this.name, this.arguments, {this.ok, this.output, this.startedAt}) {
    if (output != null) finish(ok, output!);
  }

  void finish(bool? success, String result) {
    ok = success;
    output = result;
    savedPod = null;
    // Links are derived from the committed result, never from prose or pending calls.
    if (name == 'capsule_save' && success == true && result.length <= 4096) {
      try {
        final pod = PodSummary.fromJson(jsonDecode(result));
        if (arguments case {'capsule': String requested, 'revision': int previous}
            when requested == pod.id &&
                previous >= 0 &&
                pod.revision == previous + 1 &&
                RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$').hasMatch(pod.id) &&
                pod.title.trim().isNotEmpty &&
                pod.title.length <= 200) {
          savedPod = pod;
        }
      } on TypeError {
        // Malformed optional summary fields must not break the transcript.
      } on FormatException {
        // Truncated or older results remain ordinary tool rows.
      }
    }
    // A successful transport can carry a failed test report.
    if (success == true && name == 'dry_run') {
      try {
        final report = jsonDecode(result);
        if (report is Map && report['ok'] == false) ok = false;
      } on FormatException {
        // Older transcripts may contain plain text.
      }
    }
  }

  final String id;
  final String name;
  final Object? arguments;
  bool? ok;
  String? output;
  PodSummary? savedPod;

  /// Start of this call, not of the turn, which may include waiting for the user.
  final DateTime? startedAt;

  // ListView recycles off-screen rows. Keep explicit choices with the call,
  // including when a second call turns an open single row into a group.
  _ToolDisclosure disclosure = _ToolDisclosure();

  bool get cancelled => output == 'Cancelled by the user.';
  TRChatToolStatus get status {
    if (ok == null) return TRChatToolStatus.running;
    final result = output ?? '';
    if (cancelled || result.startsWith('The user denied') || result.startsWith("error: the user's policy")) {
      return TRChatToolStatus.denied;
    }
    return ok! ? TRChatToolStatus.succeeded : TRChatToolStatus.failed;
  }
}

class _ErrorItem extends _Item {
  _ErrorItem(this.message, {this.turnFailed = false});
  final bool turnFailed;
  final String message;
}

class _RequestItem extends _Item {
  _RequestItem(this.id, this.request, this.state);
  final String id;
  final AgentRequest request;
  RequestState state;
  bool responding = false;
  int formVersion = 0;
}

class _AttachmentItem extends _Item {
  _AttachmentItem(this.file);
  final ChatAttachment file;
}

class _ImageItem extends _Item {
  _ImageItem(String data, this.ratio) : bytes = base64Decode(data);
  final double? ratio;
  final Uint8List bytes;
}

class _CommandItem extends _Item {
  _CommandItem(this.text);
  final String text;
}

class _NoticeItem extends _Item {
  _NoticeItem(this.message);
  final String message;
}

_Item _fromTranscript(TranscriptItem i) => switch (i) {
  UserItem(:final text, :final attachments) => _UserItem(text, attachments),
  CompactItem(:final checkpoint) => _SummaryItem.compacted(checkpoint),
  ThoughtItem(:final seconds) => _ThoughtItem(seconds),
  SummaryItem(:final id, :final text) => _SummaryItem(id, text),
  AssistantItem(:final text) => _AssistantItem(text),
  SubagentItem(:final run) => _RunItem(run),
  ToolItem(:final id, :final name, :final arguments, :final ok, :final output, :final startedAt) => _ToolItem(
    id,
    name,
    arguments,
    ok: ok,
    output: output,
    startedAt: startedAt,
  ),
  ErrorItem(:final message) => _ErrorItem(message, turnFailed: true),
  RequestItem(:final id, :final request, :final state) => _RequestItem(id, request, state),
  AssistantAttachmentItem(:final file) => _AttachmentItem(file),
  ImageItem(:final data, :final ratio) => _ImageItem(data, ratio),
};

/// Identity indexes cover the loaded interval only. Background runs can live
/// longer than their rows, so retain active controls until a terminal update.
class _TranscriptIndex {
  final tools = <String, _ToolItem>{};
  final runs = <String, _RunItem>{};
  final requests = <String, _RequestItem>{};
  final active = <String, SubagentRun>{};
  final detached = <String, _RequestItem>{};
  bool browser = false;

  void reset(Iterable<_Item> rows, [Opened? snapshot]) {
    tools.clear();
    runs.clear();
    requests.clear();
    active.clear();
    detached.clear();
    if (snapshot != null) {
      for (final request in snapshot.pendingRequests) {
        if (request.state is RequestPending) {
          requests[request.id] = detached[request.id] = _fromTranscript(request) as _RequestItem;
        }
      }
      snapshot.activeRuns.forEach(update);
    }
    browser = false;
    rows.forEach(add);
  }

  void add(_Item item) {
    switch (item) {
      case _ToolItem():
        tools[item.id] = item;
        browser |= item.name.startsWith('browser_');
      case _RunItem():
        runs[item.run.id] = item;
        update(item.run);
      case _RequestItem():
        detached.remove(item.id);
        requests[item.id] = item;
      default:
        break;
    }
  }

  void forget(_Item item) {
    switch (item) {
      case _ToolItem():
        tools.remove(item.id);
      case _RunItem():
        runs.remove(item.run.id);
      case _RequestItem():
        if (item.state is RequestPending) {
          detached[item.id] = item;
        } else {
          requests.remove(item.id);
        }
      default:
        break;
    }
  }

  void update(SubagentRun run) {
    runs[run.id]?.run = run;
    if (run.active) {
      active[run.id] = run;
    } else {
      active.remove(run.id);
    }
  }
}

/// WS updates that race an HTTP prepend win over the older HTTP snapshot.
/// Drop these references with the request, even on failure or route change.
class _PageRead {
  final runs = <String, SubagentRun>{};
  final tools = <String, ToolResultEvent>{};
  final requests = <String, RequestState>{};

  void reconcile(_Item row) {
    switch (row) {
      case _RunItem():
        row.run = runs[row.run.id] ?? row.run;
      case _ToolItem():
        final result = tools[row.id];
        if (result != null) row.finish(result.ok, result.output);
      case _RequestItem():
        row.state = requests[row.id] ?? row.state;
      default:
        break;
    }
  }
}
