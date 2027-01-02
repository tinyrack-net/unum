part of '../core_client.dart';

class ArchiveList {
  ArchiveList(this.days, this.conversations, this.nextCursor);

  ArchiveList.fromJson(Map<String, dynamic> j)
    : days = j['days'] as int,
      nextCursor = j['next_cursor'] as String?,
      conversations = [
        for (final row in j['conversations'] as List)
          ArchivedConversation.fromJson(row as Map<String, dynamic>),
      ];

  final int days;
  final List<ArchivedConversation> conversations;
  final String? nextCursor;
}

class ArchivedConversation {
  ArchivedConversation.fromJson(Map<String, dynamic> j)
    : conversation = ConversationSummary.fromJson(j['conversation'] as Map<String, dynamic>),
      projectName = j['project_name'] as String?,
      archivedAt = j['archived_at'] as int;

  final ConversationSummary conversation;
  final int archivedAt;
  final String? projectName;
}

class SearchPage {
  const SearchPage({required this.items, required this.more});
  SearchPage.fromJson(Map<String, dynamic> j)
    : items = [for (final item in j['items'] as List) SearchHit.fromJson(item)],
      more = List<String>.from(j['more'] as List);

  final List<SearchHit> items;
  final List<String> more;
}

class SearchHit {
  const SearchHit({
    required this.kind,
    required this.id,
    required this.title,
    this.detail = '',
    this.snippet = '',
    this.project,
    this.index,
    this.count = 0,
  });
  SearchHit.fromJson(Map<String, dynamic> j)
    : this(
        kind: j['kind'] as String,
        id: j['id'] as String,
        title: j['title'] as String,
        detail: j['detail'] as String? ?? '',
        snippet: j['snippet'] as String? ?? '',
        project: j['project'] as String?,
        index: j['index'] as int?,
        count: j['count'] as int? ?? 0,
      );

  final String kind, id, title, detail, snippet;
  final String? project;
  final int? index;
  final int count;
}

class ConversationPage {
  ConversationPage.fromJson(Map<String, dynamic> j)
    : main = j['main'] == null ? null : ConversationSummary.fromJson(j['main']),
      items = [for (final item in j['items'] as List) ConversationSummary.fromJson(item)],
      nextCursor = j['next_cursor'] as String?;

  final ConversationSummary? main;
  final List<ConversationSummary> items;
  final String? nextCursor;
}

class ConversationSummary {
  final bool isMain;
  ConversationSummary.fromJson(Map<String, dynamic> j)
    : isMain = j['is_main'] as bool? ?? false,
      id = j['id'] as String,
      title = j['title'] as String,
      createdAt = DateTime.fromMillisecondsSinceEpoch((j['created_at'] as int) * 1000),
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
      project = j['project'] as String?;

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// The project it belongs to; null for a global conversation.
  final String? project;
}

/// Chat projections omit task text, activity, response and result. Use
/// [CoreApi.watchSubagent] to inspect active or historical runs.
class SubagentRun {
  SubagentRun.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      batch = j['batch'] as String,
      model = j['model'] as String,
      status = j['status'] as String,
      steps = j['steps'] as int,
      inputTokens = j['usage']?['input'] as int? ?? 0,
      outputTokens = j['usage']?['output'] as int? ?? 0,
      estimated = j['usage']?['estimated'] as bool? ?? false,
      startedAt = j['started_at'] as int,
      finishedAt = j['finished_at'] as int?,
      response = j['response'] as String? ?? '',
      result = j['result'] as String?,
      activity = (j['activity'] as List).cast<Map<String, dynamic>>(),
      agentId = j['agent_id'] as String?,
      agent = j['task']['agent'] as String,
      title = j['task']['title'] as String,
      task = j['task']['task'] as String;
  final String id, batch, model, status, agent, title, task;
  final String? agentId;
  final int steps, startedAt, inputTokens, outputTokens;
  final bool estimated;
  final int? finishedAt;
  final String response;
  final String? result;
  final List<Map<String, dynamic>> activity;
  // Older histories contain only tool calls and a terminal result.
  int responseOffset(int index) =>
      ((activity[index]['response_offset'] as int?) ?? 0).clamp(0, response.length);
  bool get active => const {'queued', 'running', 'waiting_for_approval'}.contains(status);
}
