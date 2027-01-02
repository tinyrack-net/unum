part of '../core_client.dart';

/// [itemStart] counts preceding raw entries, not rendered rows. [turnStart]
/// counts preceding users, including the prompt of a split first turn.
class TranscriptPage {
  const TranscriptPage(this.items, {this.itemStart = 0, this.turnStart = 0});

  TranscriptPage.fromJson(Map<String, dynamic> j)
    : items = [for (final item in j['items'] as List) TranscriptItem.fromJson(item)],
      itemStart = j['item_start'] as int,
      turnStart = j['turn_start'] as int;

  final List<TranscriptItem> items;
  final int itemStart, turnStart;
  int get end => items.fold(itemStart, (n, item) => n + (item is ToolGroupItem ? item.count : 1));
}

/// One stored transcript entry.
sealed class TranscriptItem {
  const TranscriptItem();

  static TranscriptItem fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'user' => UserItem(
      j['text'] as String,
      attachments: (j['attachments'] as List? ?? const [])
          .map((a) => ChatAttachment.fromJson(a as Map<String, dynamic>))
          .toList(),
      route: j['route'] == null ? null : TurnModel.fromJson(j['route'] as Map<String, dynamic>),
    ),
    'compacted' => CompactItem(Checkpoint.fromJson(j['checkpoint'])),
    'thought' => ThoughtItem(j['seconds'] as int),
    'summary' => SummaryItem(j['id'] as String, j['text'] as String),
    'assistant' => AssistantItem(j['text'] as String, usageCalls: _usageCalls(j), usageTotal: _usageTotal(j)),
    'subagent' => SubagentItem(SubagentRun.fromJson(j['run'] as Map<String, dynamic>)),
    'tool_group' => ToolGroupItem(
      j['id'] as String,
      j['start'] as int,
      j['count'] as int,
      j['tools'] as int? ?? j['count'] as int,
    ),
    'tool' => ToolItem(
      j['id'] as String,
      j['name'] as String,
      j['arguments'],
      ok: j['ok'] as bool?,
      output: j['output'] as String?,
      startedAt: _unixSeconds(j['started_at']),
    ),
    'request' => RequestItem(
      j['id'] as String,
      AgentRequest.fromJson(j['request'] as Map<String, dynamic>),
      RequestState.fromJson(j['state'] as Map<String, dynamic>),
    ),
    'assistant_attachment' => AssistantAttachmentItem(
      ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
    ),
    'image' => ImageItem(j['mime'] as String, j['data'] as String, _imageRatio(j['size'])),
    _ => ErrorItem(j['message'] as String? ?? currentMessages.errorUnknownItem(j['type'].toString())),
  };
}

/// The model a turn used. A conversation keeps it for later turns.
class TurnModel {
  const TurnModel(this.provider, this.model, {this.contextWindow, this.agentId, this.effort});
  final String? effort;
  final String? agentId;
  final int? contextWindow;
  TurnModel.fromJson(Map<String, dynamic> j)
    : provider = j['provider'] as String,
      model = j['model'] as String,
      agentId = j['agent_id'] as String?,
      effort = j['effort'] as String?,
      contextWindow = j['context_window'] as int?;
  final String provider, model;
}

/// A model chosen for a conversation. Sent only when the user changes it;
/// otherwise the server keeps the conversation's model.
class ModelSelection {
  const ModelSelection(
    String this.provider,
    String this.model, {
    this.contextWindow,
    this.agentId,
    this.effort,
  });

  /// Let the server resolve this profile's model, including its system fallback.
  const ModelSelection.agent(String this.agentId)
    : provider = null,
      model = null,
      contextWindow = null,
      effort = null;

  /// A thinking level in the provider's vocabulary. Null inherits.
  final String? effort;
  final String? provider, model, agentId;
  final int? contextWindow;
  Map<String, dynamic> toJson() => {
    'mode': provider == null ? 'agent' : 'pinned',
    'agent_id': ?agentId,
    'provider': ?provider,
    'model': ?model,
    'context_window': ?contextWindow,
    'effort': ?effort,
  };

  /// The conversation's model: the route of its last message.
  static ModelSelection? restore(List<TranscriptItem> items, {TurnModel? latestRoute}) {
    final route = latestRoute ?? items.reversed.whereType<UserItem>().firstOrNull?.route;
    return route == null
        ? null
        : ModelSelection(
            route.provider,
            route.model,
            contextWindow: route.contextWindow,
            agentId: route.agentId,
            effort: route.effort,
          );
  }
}

class GalleryPage {
  const GalleryPage(this.items, this.start, this.total, {this.previousCursor, this.nextCursor});
  final List<ChatAttachment> items;
  final int start, total;
  final String? previousCursor, nextCursor;
  factory GalleryPage.fromJson(Map<String, dynamic> j) => GalleryPage(
    [for (final item in j['items'] as List) ChatAttachment.fromJson(item as Map<String, dynamic>)],
    j['start'] as int,
    j['total'] as int,
    previousCursor: j['previous_cursor'] as String?,
    nextCursor: j['next_cursor'] as String?,
  );
}

class FileQuery {
  const FileQuery({this.q = '', this.filters = '', this.deletedLabel = ''});
  final String q, filters, deletedLabel;
  bool get empty => q.isEmpty && filters.isEmpty;
}

class FileTimeline {
  const FileTimeline(this.days, this.count, this.bytes, this.transfers, {this.matches, this.nextCursor});
  final int? matches;
  final String? nextCursor;
  FileTimeline append(FileTimeline page) => FileTimeline(
    days,
    count,
    bytes,
    [...transfers, ...page.transfers],
    matches: matches,
    nextCursor: page.nextCursor,
  );
  factory FileTimeline.fromJson(Map<String, dynamic> j) => FileTimeline(
    j['days'] as int,
    j['count'] as int,
    j['bytes'] as int,
    [for (final t in j['transfers'] as List) FileTransfer.fromJson(t as Map<String, dynamic>)],
    matches: j['matches'] as int?,
    nextCursor: j['next_cursor'] as String?,
  );
  final int days, count, bytes;
  final List<FileTransfer> transfers;
}

class FileTransfer {
  final String? transferId;
  FileTransfer.fromJson(Map<String, dynamic> j)
    : transferId = j['transfer_id'] as String?,
      file = ChatAttachment.fromJson(j['file'] as Map<String, dynamic>),
      conversation = j['conversation'] as String,
      title = j['title'] as String?,
      received = j['received'] as bool,
      kept = j['kept'] as bool,
      sentAt = DateTime.fromMillisecondsSinceEpoch((j['sent_at'] as int) * 1000),
      expiresAt = j['expires_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((j['expires_at'] as int) * 1000);
  final ChatAttachment file;
  final String conversation;
  final String? title;
  final bool received, kept;
  final DateTime sentAt;
  final DateTime? expiresAt;
}

class ChatAttachment {
  const ChatAttachment(this.id, this.name, this.mime, this.size, this.width, this.height, [this.removal])
    : isReference = false;

  // Draft-only provenance. Never mutate a transcript entry or treat it as a pending upload.
  ChatAttachment.reference(ChatAttachment file)
    : id = file.id,
      name = file.name,
      mime = file.mime,
      size = file.size,
      width = file.width,
      height = file.height,
      removal = file.removal,
      isReference = true;
  final bool isReference;
  final String? removal;
  factory ChatAttachment.fromJson(Map<String, dynamic> j) => ChatAttachment(
    j['id'] as String,
    j['name'] as String,
    j['mime'] as String,
    j['size'] as int,
    j['width'] as int?,
    j['height'] as int?,
    j['removal'] as String?,
  );
  final String id, name, mime;
  final int size;
  final int? width, height;
  bool get isImage => width != null;
}

class UserItem extends TranscriptItem {
  const UserItem(this.text, {this.route, this.attachments = const []});
  final List<ChatAttachment> attachments;
  final TurnModel? route;
  final String text;
}

class ThoughtItem extends TranscriptItem {
  const ThoughtItem(this.seconds);
  final int seconds;
}

class SummaryItem extends TranscriptItem {
  const SummaryItem(this.id, this.text);
  final String id;
  final String text;
}

class AssistantAttachmentItem extends TranscriptItem {
  const AssistantAttachmentItem(this.file);
  final ChatAttachment file;
}

/// Provider-reported counters. Omitted values are not measured zeroes.
class ResponseUsageCall {
  const ResponseUsageCall({
    required this.model,
    this.input,
    this.output,
    this.cacheRead,
    this.cacheCreation,
    this.reasoning,
  });

  final String model;
  final int? input, output, cacheRead, cacheCreation, reasoning;

  ResponseUsageCall.fromJson(Map<String, dynamic> j)
    : model = j['model'] as String,
      input = j['input'] as int?,
      output = j['output'] as int?,
      cacheRead = j['cache_read'] as int?,
      cacheCreation = j['cache_creation'] as int?,
      reasoning = j['reasoning'] as int?;
}

List<ResponseUsageCall> _usageCalls(Map<String, dynamic> j) => [
  for (final call in j['usage_calls'] as List? ?? const [])
    ResponseUsageCall.fromJson(call as Map<String, dynamic>),
];

/// Immutable prefix through this reply, independent of the loaded transcript page.
class ResponseUsageTotal {
  const ResponseUsageTotal({
    required this.responses,
    this.input,
    this.output,
    this.cacheRead,
    this.cacheCreation,
    this.reasoning,
    this.pairedInput = 0,
    this.pairedRead = 0,
    this.partial = false,
  });

  final int responses, pairedInput, pairedRead;
  final int? input, output, cacheRead, cacheCreation, reasoning;
  final bool partial;

  ResponseUsageTotal.fromJson(Map<String, dynamic> j)
    : responses = j['responses'] as int,
      input = j['input'] as int?,
      output = j['output'] as int?,
      cacheRead = j['cache_read'] as int?,
      cacheCreation = j['cache_creation'] as int?,
      reasoning = j['reasoning'] as int?,
      pairedInput = j['paired_input'] as int,
      pairedRead = j['paired_read'] as int,
      partial = j['partial'] as bool;
}

ResponseUsageTotal? _usageTotal(Map<String, dynamic> j) =>
    j['usage_total'] == null ? null : ResponseUsageTotal.fromJson(j['usage_total'] as Map<String, dynamic>);

class AssistantItem extends TranscriptItem {
  const AssistantItem(this.text, {this.usageCalls = const [], this.usageTotal});
  final List<ResponseUsageCall> usageCalls;
  final ResponseUsageTotal? usageTotal;
  final String text;
}

class SubagentItem extends TranscriptItem {
  const SubagentItem(this.run);
  final SubagentRun run;
}

/// A contiguous range in the original transcript, not a new stored entry.
class ToolGroupItem extends TranscriptItem {
  const ToolGroupItem(this.id, this.start, this.count, this.tools);
  final String id;
  final int start, count, tools;
}

class ToolItem extends TranscriptItem {
  const ToolItem(this.id, this.name, this.arguments, {this.ok, this.output, this.startedAt});
  final String id;
  final String name;
  final Object? arguments;
  final bool? ok;
  final String? output;

  /// When this call started. Null in transcripts from older servers.
  final DateTime? startedAt;
}

DateTime? _unixSeconds(Object? seconds) =>
    seconds is int ? DateTime.fromMillisecondsSinceEpoch(seconds * 1000) : null;

double? _imageRatio(Object? size) => switch (size) {
  [int w, int h] when w > 0 && h > 0 => w / h,
  _ => null,
};

/// An image for the user (a browser screenshot), base64.
class ImageItem extends TranscriptItem {
  const ImageItem(this.mime, this.data, [this.ratio]);
  final double? ratio;
  final String mime;
  final String data;
}

class ErrorItem extends TranscriptItem {
  const ErrorItem(this.message);
  final String message;
}

/// A request from the agent that waits for the user (mirrors
/// `proto::client::{RequestKind, RequestState}`).
class RequestItem extends TranscriptItem {
  const RequestItem(this.id, this.request, this.state);
  final String id;
  final AgentRequest request;
  final RequestState state;
}
