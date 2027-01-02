part of '../core_client.dart';

typedef ResourceVersions = ({
  String instanceId,
  int projects,
  int conversations,
  Map<String, int> collections,
});

extension ResourceVersionWire on ResourceVersions {
  static String? fileConversation(Map<String, dynamic> json) => json['file_conversation'] as String?;

  static ResourceVersions decode(Map<String, dynamic> json) => (
    instanceId: json['instance_id'] as String,
    projects: json['projects'] as int,
    conversations: json['conversations'] as int,
    collections: (json['collections'] as Map?)?.cast<String, int>() ?? const {},
  );

  ResourceVersions merge(ResourceVersions other) => (
    instanceId: instanceId,
    projects: projects > other.projects ? projects : other.projects,
    conversations: conversations > other.conversations ? conversations : other.conversations,
    collections: {
      ...collections,
      for (final entry in other.collections.entries)
        if ((collections[entry.key] ?? -1) < entry.value) entry.key: entry.value,
    },
  );
}

/// Committed sidebar metadata. Only changes carry a notification intent.
class ConversationActivity {
  const ConversationActivity({
    required this.id,
    this.project,
    this.state = 'idle',
    this.outcome,
    this.resultSeq = 0,
    this.readSeq = 0,
    this.phase,
    this.startedAtMs,
    this.turnId,
    this.revision = 0,
  });
  final String id, state;
  final String? project, outcome, turnId;
  final TurnPhase? phase;
  ConversationActivity withPhase(TurnPhase value) => ConversationActivity(
    id: id,
    project: project,
    state: state,
    outcome: outcome,
    resultSeq: resultSeq,
    readSeq: readSeq,
    startedAtMs: startedAtMs,
    turnId: turnId,
    revision: revision,
    phase: value,
  );
  final int? startedAtMs;
  final int resultSeq, readSeq, revision;
  bool get unread => resultSeq > readSeq;
  ConversationActivity.fromJson(Map<String, dynamic> j)
    : phase = null,
      id = j['id'],
      project = j['project'],
      state = j['state'],
      outcome = j['outcome'],
      turnId = j['turn_id'],
      startedAtMs = j['started_at_ms'],
      resultSeq = j['result_seq'],
      readSeq = j['read_seq'],
      revision = j['revision'];
}
