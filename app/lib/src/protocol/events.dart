part of '../core_client.dart';

/// Events sent by core on the chat socket.
class Checkpoint {
  Checkpoint.fromJson(Map<String, dynamic> j)
    : summary = j['summary'],
      model = j['model'],
      before = j['before'],
      after = j['after'],
      coveredUntil = j['covered_until'],
      createdAt = j['created_at'],
      trigger = j['trigger'];
  final String summary, model, trigger;
  final int before, after, coveredUntil, createdAt;
}

class CompactItem extends TranscriptItem {
  CompactItem(this.checkpoint);
  final Checkpoint checkpoint;
}

class Compacted extends CoreEvent {
  Compacted(this.checkpoint);
  final Checkpoint checkpoint;
}

class CommandResult extends CoreEvent {
  CommandResult(this.text);
  final String text;
}

/// Where a context window comes from (`WindowSource` in crates/proto).
enum WindowSource { configured, provider, known, fallback }

class ContextChanged extends CoreEvent {
  const ContextChanged();
}

class ContextUsage extends CoreEvent {
  ContextUsage.fromJson(Map<String, dynamic> j, {this.id, this.revision, this.requestId})
    : model = j['model'],
      window = j['window'],
      windowSource = WindowSource.values.asNameMap()[j['window_source']] ?? WindowSource.fallback,
      fixed = j['fixed'],
      history = j['history'],
      budget = j['budget'],
      summary = j['summary'],
      compactAt = j['compact_at'] as int? ?? 0,
      measured = j['measured'] as bool? ?? false;
  final String model;
  final String? id;
  final int? revision, requestId;
  final int window, fixed, history, budget, summary, compactAt;
  final WindowSource windowSource;

  /// The provider counted the latest request; otherwise every number is a
  /// local estimate.
  final bool measured;

  /// Tokens of the next request.
  int get used => fixed + history;
  double get fraction => window > 0 ? (used / window).clamp(0, 1).toDouble() : 0;
  int get percent => (fraction * 100).round();
}

enum GoalStatus { active, paused, blocked, completed }

enum GoalAction {
  pause,
  resume,
  clear;

  static GoalAction? parse(String args) => values.where((a) => a.name == args.trim()).firstOrNull;
}

class Goal {
  const Goal({
    required this.objective,
    required this.status,
    required this.continuations,
    required this.createdAt,
    this.id,
    this.reason,
  });
  final String? id;
  final String objective;
  final GoalStatus status;
  final int continuations, createdAt;
  final String? reason;

  Map<String, dynamic> toJson() => {
    'id': ?id,
    'objective': objective,
    'status': status.name,
    'continuations': continuations,
    'created_at': createdAt,
    'reason': reason,
  };

  static Goal? fromJson(Map<String, dynamic>? json) => json == null
      ? null
      : Goal(
          id: json['id'],
          objective: json['objective'],
          status: GoalStatus.values.byName(json['status']),
          continuations: json['continuations'],
          createdAt: json['created_at'],
          reason: json['reason'],
        );
}

class GoalChanged extends CoreEvent {
  const GoalChanged(this.goal);
  final Goal? goal;
}

enum ChatCommand {
  compact,
  help,
  resume,
  goal;

  Map<String, dynamic> toJson(String args, {Goal? replaceGoal}) {
    if (this == goal) {
      final action = GoalAction.parse(args);
      if (action != null) return {'name': 'goal_${action.name}'};
      return {'name': name, 'objective': args.trim(), 'replace_goal': ?replaceGoal?.toJson()};
    }
    return {'name': name, if (this == compact) 'instructions': args};
  }
}

enum QueueAction { beginEdit, cancelEdit, remove, edit, move, steer, pause, resume }

Map<String, dynamic> _attachmentFields(List<ChatAttachment> files) {
  final refs = [
    for (final file in files)
      if (file.isReference) file.id,
  ];
  return {
    'attachments': [for (final file in files) file.id],
    if (refs.isNotEmpty) 'attachment_refs': refs,
  };
}

class QueuedMessage {
  const QueuedMessage(
    this.id,
    this.text, {
    this.attachments = const [],
    this.steer = false,
    this.interrupt = false,
  }) : assert(!steer || !interrupt);
  factory QueuedMessage.fromJson(Map<String, dynamic> j) {
    final refs = (j['attachment_refs'] as List? ?? const []).toSet();
    final files = [for (final file in j['attachments'] as List? ?? const []) ChatAttachment.fromJson(file)];
    return QueuedMessage(
      j['id'],
      j['text'],
      steer: j['steer'],
      interrupt: j['interrupt'] ?? false,
      attachments: [for (final file in files) refs.contains(file.id) ? ChatAttachment.reference(file) : file],
    );
  }
  final String id, text;
  final List<ChatAttachment> attachments;
  final bool steer, interrupt;

  Map<String, dynamic> toJson() => {
    'type': 'queue_add',
    'id': id,
    'text': text,
    'steer': steer,
    if (interrupt) 'interrupt': true,
    ..._attachmentFields(attachments),
  };
}

class QueueChange {
  const QueueChange(this.revision, this.action, {this.id, this.text, this.index});
  final int revision;
  final QueueAction action;
  final String? id, text;
  final int? index;

  Map<String, dynamic> toJson() => {
    'type': 'queue_change',
    'revision': revision,
    'action': switch (action) {
      QueueAction.beginEdit => 'begin_edit',
      QueueAction.cancelEdit => 'cancel_edit',
      _ => action.name,
    },
    'id': ?id,
    'text': ?text,
    'index': ?index,
  };
}

class QueueChanged extends CoreEvent {
  const QueueChanged(this.revision, this.paused, this.pending);
  final int revision;
  final bool paused;
  final List<QueuedMessage> pending;
}

class QueueEditing extends CoreEvent {
  const QueueEditing(this.id);
  final String id;
}

class QueueAck extends CoreEvent {
  const QueueAck(this.id, [this.message]);
  final String id;
  final String? message;
}

class QueueError extends CoreEvent {
  const QueueError(this.message);
  final String message;
}

class QueueApplied extends CoreEvent {
  const QueueApplied(this.id, this.item, this.steer);
  final String id;
  final UserItem item;
  final bool steer;
}

sealed class CoreEvent {
  const CoreEvent();

  static CoreEvent fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'opened' => Opened(
      j['id'] as String?,
      [for (final i in j['items'] as List) TranscriptItem.fromJson(i as Map<String, dynamic>)],
      running: j['running'] as bool,
      goal: Goal.fromJson(j['goal']),
      itemStart: j['item_start'] as int? ?? 0,
      turnStart: j['turn_start'] as int? ?? 0,
      latestRoute: j['latest_route'] == null ? null : TurnModel.fromJson(j['latest_route']),
      pendingRequests: [
        for (final item in j['pending_requests'] as List? ?? const [])
          if (TranscriptItem.fromJson(item) case final RequestItem request) request,
      ],
      activeRuns: [for (final run in j['active_runs'] as List? ?? const []) SubagentRun.fromJson(run)],
      revision: j['revision'],
      requestId: j['request_id'],
      usage: j['usage'] == null ? null : ContextUsage.fromJson(j['usage']),
      resultSeq: j['result_seq'] as int?,
      activity: j['activity'] == null ? null : TurnActivity.fromJson(j['activity']),
    ),
    'goal_changed' => GoalChanged(Goal.fromJson(j['goal'])),
    'queue_changed' => QueueChanged(j['revision'], j['paused'], [
      for (final entry in j['pending'] as List) QueuedMessage.fromJson(entry),
    ]),
    'queue_editing' => QueueEditing(j['id']),
    'queue_ack' => QueueAck(j['id'], j['message']),
    'queue_error' => QueueError(j['message']),
    'queue_applied' => QueueApplied(j['id'], TranscriptItem.fromJson(j['item']) as UserItem, j['steer']),
    'compacted' => Compacted(Checkpoint.fromJson(j['checkpoint'])),
    'command_result' => CommandResult(j['text']),
    'context_changed' => const ContextChanged(),
    'context_usage' => ContextUsage.fromJson(
      j['usage'],
      id: j['id'],
      revision: j['revision'],
      requestId: j['request_id'],
    ),
    'activity' => TurnActivity.fromJson(j['activity']),
    'thought' => ThoughtEvent(j['seconds'] as int),
    'summary_delta' => SummaryDelta(j['id'] as String, j['text'] as String),
    'created' => Created(ConversationSummary.fromJson(j['conversation'] as Map<String, dynamic>)),
    'assistant_start' => const AssistantStart(),
    // A metadata-only delta leaves the text unchanged on older clients.
    'assistant_delta' when j['text'] == '' && j['usage_calls'] != null => AssistantUsage(
      _usageCalls(j),
      usageTotal: _usageTotal(j),
    ),
    'assistant_delta' => AssistantDelta(j['text'] as String),
    'subagent' => SubagentEvent(SubagentRun.fromJson(j['run'] as Map<String, dynamic>)),
    'tool_call' => ToolCallEvent(
      j['id'] as String,
      j['name'] as String,
      j['arguments'],
      startedAt: _unixSeconds(j['started_at']),
    ),
    'tool_result' => ToolResultEvent(j['id'] as String, j['ok'] as bool, j['output'] as String),
    'request' => RequestEvent(j['id'] as String, AgentRequest.fromJson(j['request'] as Map<String, dynamic>)),
    'request_updated' => RequestUpdated(
      j['id'] as String,
      RequestState.fromJson(j['state'] as Map<String, dynamic>),
    ),
    'assistant_attachment' => AssistantAttachmentEvent(
      ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
    ),
    'image' => ImageEvent(j['mime'] as String, j['data'] as String, _imageRatio(j['size'])),
    'turn_done' => TurnDone(resultSeq: j['result_seq'] as int?, stopped: j['stopped'] as bool? ?? false),
    _ => CoreError(j['message'] as String? ?? currentMessages.errorUnknownEvent(j['type'].toString())),
  };
}

class AssistantAttachmentEvent extends CoreEvent {
  const AssistantAttachmentEvent(this.file);
  final ChatAttachment file;
}

class ImageEvent extends CoreEvent {
  const ImageEvent(this.mime, this.data, [this.ratio]);
  final double? ratio;
  final String mime;
  final String data;
}

class ThoughtEvent extends CoreEvent {
  const ThoughtEvent(this.seconds);
  final int seconds;
}

class SummaryDelta extends CoreEvent {
  const SummaryDelta(this.id, this.text);
  final String id;
  final String text;
}

enum TurnPhase { compacting, preparing, reasoning, generating, executing, reviewing, responding }

class TurnActivity extends CoreEvent {
  const TurnActivity(this.phase, this.tool, this.startedAt, this.updatedAt);
  final TurnPhase phase;
  final String? tool;
  final DateTime startedAt;
  final DateTime updatedAt;
  factory TurnActivity.fromJson(Map<String, dynamic> j) => TurnActivity(
    TurnPhase.values.byName(j['phase'] as String),
    j['tool'] as String?,
    DateTime.fromMillisecondsSinceEpoch((j['started_at'] as int) * 1000),
    DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
  );
}

class Opened extends CoreEvent {
  const Opened(
    this.id,
    this.items, {
    required this.running,
    this.itemStart = 0,
    this.turnStart = 0,
    this.latestRoute,
    this.pendingRequests = const [],
    this.activeRuns = const [],
    this.goal,
    this.activity,
    this.resultSeq,
    this.usage,
    this.revision,
    this.requestId,
  });
  final ContextUsage? usage;
  final int? revision, requestId;
  final int? resultSeq;
  final TurnActivity? activity;
  final String? id;
  final List<TranscriptItem> items;
  final int itemStart, turnStart;
  final TurnModel? latestRoute;
  // Sidecars, not transcript entries: never include them in raw cursors.
  final List<RequestItem> pendingRequests;
  final List<SubagentRun> activeRuns;
  final Goal? goal;
  final bool running;
}

class Created extends CoreEvent {
  const Created(this.conversation);
  final ConversationSummary conversation;
}

class AssistantStart extends CoreEvent {
  const AssistantStart();
}

class AssistantUsage extends CoreEvent {
  const AssistantUsage(this.usageCalls, {this.usageTotal});
  final List<ResponseUsageCall> usageCalls;
  final ResponseUsageTotal? usageTotal;
}

class AssistantDelta extends CoreEvent {
  const AssistantDelta(this.text);
  final String text;
}

class SubagentEvent extends CoreEvent {
  const SubagentEvent(this.run, {this.insert = false});
  // Only a batch creates entries. A single update may belong to a run
  // outside the loaded window and must never advance the raw item cursor.
  final bool insert;
  final SubagentRun run;
}

class ToolCallEvent extends CoreEvent {
  const ToolCallEvent(this.id, this.name, this.arguments, {this.startedAt});
  final String id;
  final String name;
  final Object? arguments;
  final DateTime? startedAt;
}

class ToolResultEvent extends CoreEvent {
  const ToolResultEvent(this.id, this.ok, this.output);
  final String id;
  final bool ok;
  final String output;
}

class RequestEvent extends CoreEvent {
  const RequestEvent(this.id, this.request);
  final String id;
  final AgentRequest request;
}

class RequestUpdated extends CoreEvent {
  const RequestUpdated(this.id, this.state);
  final String id;
  final RequestState state;
}

class TurnDone extends CoreEvent {
  const TurnDone({this.stopped = false, this.resultSeq});
  final int? resultSeq;
  final bool stopped;
}

class CoreError extends CoreEvent {
  const CoreError(this.message);
  final String message;
}
