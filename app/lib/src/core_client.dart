import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart' show DeepCollectionEquality;

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'closing_socket_io.dart' if (dart.library.js_interop) 'closing_socket_web.dart';
import 'connect/invite.dart';
import 'connect/management.dart';
import 'connect/read_client.dart';

export 'connect/invite.dart' show ConnectInvite;
export 'connect/management.dart';
export 'connect/push_event.dart';

part 'connect/admin.dart';
part 'connect/broker.dart';
part 'protocol/activity.dart';
part 'protocol/administration.dart';
part 'protocol/agents.dart';
part 'protocol/browser_and_access.dart';
part 'protocol/capsules.dart';
part 'protocol/chat_connection.dart';
part 'protocol/connection.dart';
part 'protocol/conversations.dart';
part 'protocol/environments.dart';
part 'protocol/events.dart';
part 'protocol/providers.dart';
part 'protocol/requests.dart';
part 'protocol/skills_and_policy.dart';
part 'protocol/status.dart';
part 'protocol/status.g.dart';
part 'protocol/transcript.dart';
part 'protocol/workspace.dart';

class CoreApi {
  final String? setupTicket;
  final void Function(Uri)? onMutation;
  final void Function(ApiException)? onFailure;
  final void Function()? onSuccess;
  CoreApi(
    this.config, {
    http.Client? client,
    this.setupTicket,
    this.onMutation,
    this.onFailure,
    this.onSuccess,
  }) : _http = _transport(config, client);

  static http.Client _transport(CoreConfig config, http.Client? client) {
    final connect = config.connectClient;
    if (connect != null) {
      if (client != null) throw ArgumentError('Cannot mix Connect and direct transports');
      return connect;
    }
    if (client is ConnectReadClient) throw ArgumentError('Use CoreConfig.connect');
    return config.backend?.client ?? client ?? http.Client();
  }

  final CoreConfig config;
  final http.Client _http;

  Map<String, String> get _headers => config.connectClient != null
      ? const {}
      : {
          'content-type': 'application/json',
          if (config.token != null) 'authorization': 'Bearer ${config.token}',
        };

  // A stalled mobile connection may never finish a read. Time out metadata
  // requests at the transport boundary, before parsing or applying a result.
  // Writes and large object transfers are deliberately not retried here.
  Future<http.Response> _metadata(Uri url) =>
      _http.get(url, headers: _headers).timeout(const Duration(seconds: 15));

  // Setup and auth -----------------------------------------------------------

  Future<ServerStatus> status() async {
    return _observed(() async {
      final json = await _decode(
        _http.get(config.http('/api/status')),
        readOnly: true,
        limit: const Duration(seconds: 8),
      );
      try {
        return ServerStatus.fromJson(json as Map<String, dynamic>);
      } on TypeError {
        throw ApiException(0, currentMessages.coreTheServerDidNotAnswerLikeAn);
      }
    });
  }

  Future<Map<String, dynamic>> oidc(String action, Map<String, Object> input) async {
    final result = await _json(
      _http.post(config.http('/api/auth/oidc/$action'), headers: _headers, body: jsonEncode(input)),
    );
    return result as Map<String, dynamic>? ?? {};
  }

  Future<void> checkSetup(String code) async {
    await _json(
      _http.post(
        config.http('/api/setup/check'),
        headers: _headers,
        body: jsonEncode({'setup_code': code, 'setup_ticket': ?setupTicket}),
      ),
    );
  }

  /// Returns the session token.
  Future<String> setup({
    ({String origin, bool remote, bool mobile})? externalServices,
    String permissionMode = 'auto',
    required String setupCode,
    required String email,
    required String password,
    ({String draftId, String? name, String defaultModel})? connection,
    required String deviceName,
  }) async {
    final body = await _json(
      _http.post(
        config.http('/api/setup'),
        headers: _headers,
        body: jsonEncode({
          'setup_code': setupCode,
          if (externalServices case final service?)
            'external_services': {
              'origin': service.origin,
              'remote_access_enabled': service.remote,
              'mobile_notifications_enabled': service.mobile,
              'policy': 1,
            },
          'email': email,
          'permission_mode': permissionMode,
          'setup_ticket': ?setupTicket,
          'password': password,
          if (connection != null)
            'connection': {
              'draft_id': connection.draftId,
              'name': ?connection.name,
              'default_model': connection.defaultModel,
            },
          'device_name': deviceName,
        }),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  /// Returns the session token.
  Future<String> login({required String email, required String password, required String deviceName}) async {
    final body = await _json(
      _http.post(
        config.http('/api/auth/login'),
        headers: _headers,
        body: jsonEncode({'email': email, 'password': password, 'device_name': deviceName}),
      ),
    ) as Map<String, dynamic>;
    return body['token'] as String;
  }

  /// Read-only: ephemeral hub key, sealed watch/ack commands and frame/protected events.
  WebSocketChannel? watchBrowserSocket(String conversation, String tab) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/browser-watch/$conversation/$tab'));

  /// One owner tab per socket. Addresses travel only inside sealed navigate packets.
  WebSocketChannel? directBrowserSocket(String profile) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/direct-browser/${Uri.encodeComponent(profile)}'));

  /// Sign in again for a capsule refresh. The server accepts it only for the
  /// profile and revision the owner approved, without developer diagnostics.
  /// Unlike an ordinary channel, its stream ends after the peer has closed.
  WebSocketChannel? capsuleBrowserSocket(String profile, String capsule, int revision) {
    if (config.backend != null) return null;
    final uri = config.ws('/ws/direct-browser/${Uri.encodeComponent(profile)}');
    return connectClosing(
      uri.replace(queryParameters: {...uri.queryParameters, 'capsule': capsule, 'revision': '$revision'}),
    );
  }

  /// Sealed browser frames and input. Null for local demo sessions.
  WebSocketChannel? browserSocket(String conversation, String request) => config.backend != null
      ? null
      : WebSocketChannel.connect(config.ws('/ws/browser/$conversation/$request'));

  Future<void> resetPassword({required String email, required String code, required String password}) =>
      _json(
        _http.post(
          config.http('/api/auth/reset'),
          headers: _headers,
          body: jsonEncode({'email': email, 'code': code, 'password': password}),
        ),
      );

  Future<AccountInfo> _account(Future<http.Response> response) async =>
      AccountInfo.fromJson(await _json(response) as Map<String, dynamic>);

  Future<AccountInfo> me() => _account(_metadata(config.http('/api/me')));
  Future<AccountInfo> updateProfile({required String email, required String displayName}) => _account(
    _http.patch(
      config.http('/api/me'),
      headers: _headers,
      body: jsonEncode({'email': email, 'display_name': displayName}),
    ),
  );
  Future<AdminResources> adminResources() async => AdminResources.fromJson(
    await _json(_metadata(config.http('/api/admin/resources'))) as Map<String, dynamic>,
  );

  Future<AdminResources> updateAdminResources(int revision, Map<String, int> values) async =>
      AdminResources.fromJson(
        await _json(
          _http.put(
            config.http('/api/admin/resources'),
            headers: _headers,
            body: jsonEncode({'revision': revision, 'values': values}),
          ),
        ) as Map<String, dynamic>,
      );

  Future<List<AccountInfo>> users() async {
    final body = await _json(_metadata(config.http('/api/admin/users')));
    return (body as List).cast<Map<String, dynamic>>().map(AccountInfo.fromJson).toList();
  }

  Future<AccountInfo> createUser({
    required String email,
    required String displayName,
    required AccountRole role,
    required String password,
  }) => _account(
    _http.post(
      config.http('/api/admin/users'),
      headers: _headers,
      body: jsonEncode({
        'email': email,
        'display_name': displayName,
        'role': role.name,
        'password': password,
      }),
    ),
  );
  Future<AccountInfo> updateUser(
    String id, {
    String? email,
    String? displayName,
    AccountRole? role,
    AccountStatus? status,
  }) => _account(
    _http.patch(
      config.http('/api/admin/users/$id'),
      headers: _headers,
      body: jsonEncode({
        'email': ?email,
        'display_name': ?displayName,
        'role': ?role?.name,
        'status': ?status?.name,
      }),
    ),
  );
  Future<void> revokeUserSessions(String id) =>
      _json(_http.delete(config.http('/api/admin/users/$id/sessions'), headers: _headers));
  Future<String> issueResetCode(String id) async {
    final body = await _json(
      _http.post(config.http('/api/admin/users/$id/password-reset'), headers: _headers),
    ) as Map<String, dynamic>;
    return body['code'] as String;
  }

  Future<void> logout() => _json(_http.post(config.http('/api/auth/logout'), headers: _headers));

  Future<void> changePassword(String current, String next) => _json(
    _http.post(
      config.http('/api/auth/password'),
      headers: _headers,
      body: jsonEncode({'current_password': current, 'new_password': next}),
    ),
  );

  Future<List<SessionInfo>> sessions() async {
    final body = await _json(_metadata(config.http('/api/sessions')));
    return (body as List).map((e) => SessionInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<List<OnlineDevice>> devices() async {
    final body = await _json(_metadata(config.http('/api/devices')));
    return (body as List).map((e) => OnlineDevice.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Success means queued only. Read devices again for the target's status.
  Future<void> requestDeviceUpdate(String connectionId) async {
    final body = await _json(_http.post(config.http('/api/devices/$connectionId/update'), headers: _headers));
    if (body case {'ok': true}) return;
    throw ApiException(0, currentMessages.errorResponse);
  }

  Future<void> renameSession(String id, String name) async {
    final request = http.Request('PATCH', config.http('/api/sessions/${_connectId(id)}'))
      ..followRedirects = false
      ..headers.addAll(_headers)
      ..body = jsonEncode({'name': name.trim()});
    await _json(_http.send(request).then(http.Response.fromStream));
  }

  Future<void> revokeSession(String id) =>
      _json(_http.delete(config.http('/api/sessions/$id'), headers: _headers));

  // Conversations --------------------------------------------------------------

  Future<ChatSettings> chatSettings() async =>
      ChatSettings.fromJson(await _json(_metadata(config.http('/api/settings/chat'))) as Map);

  Future<ChatSettings> updateChatSetting(ChatSetting field, String value) async => ChatSettings.fromJson(
    await _json(
      _http.patch(
        config.http('/api/settings/chat'),
        headers: _headers,
        body: jsonEncode({field.name: value}),
      ),
    ) as Map,
  );

  Future<AgentProfiles> agents() async =>
      AgentProfiles.fromJson(await _json(_metadata(config.http('/api/agents'))) as Map);

  Future<AgentPreview> agentPreview(String id) async => AgentPreview.fromJson(
    await _json(_metadata(config.http('/api/agents/${Uri.encodeComponent(id)}/preview')))
        as Map<String, dynamic>,
  );

  Future<AgentProfiles> saveAgents(AgentProfiles value) async => AgentProfiles.fromJson(
    await _json(_http.put(config.http('/api/agents'), headers: _headers, body: jsonEncode(value.toJson())))
        as Map,
  );

  Future<void> diagnostics(bool enabled) => _json(
    _http.put(config.http('/api/diagnostics'), headers: _headers, body: jsonEncode({'enabled': enabled})),
  );

  Future<PromptBlocks> prompts() async =>
      PromptBlocks.fromJson(await _json(_metadata(config.http('/api/prompts'))) as Map);

  /// Discards every edit and custom prompt of the account.
  Future<PromptBlocks> resetPrompts() async =>
      PromptBlocks.fromJson(await _json(_http.delete(config.http('/api/prompts'), headers: _headers)) as Map);

  Future<PromptBlocks> savePrompts(PromptBlocks value) async => PromptBlocks.fromJson(
    await _json(_http.put(config.http('/api/prompts'), headers: _headers, body: jsonEncode(value.toJson())))
        as Map,
  );

  Future<List<ConversationSummary>> conversations() async {
    final body = await _json(
      _http.get(config.http('/api/conversations'), headers: _headers).timeout(const Duration(seconds: 10)),
    );
    return (body as List).map((e) => ConversationSummary.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<int> projectConversationCount(String id) async {
    final uri = config.http('/api/projects/${Uri.encodeComponent(id)}/conversation-count');
    return await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10))) as int;
  }

  Future<SearchPage> search(String q, {String scope = 'all', int offset = 0}) async {
    final uri = config
        .http('/api/search')
        .replace(queryParameters: {'q': q, 'scope': scope, 'offset': '$offset'});
    return SearchPage.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<ConversationPage> conversationPage({String? project, String? cursor}) async {
    final uri = config
        .http('/api/conversations/page')
        .replace(queryParameters: {'limit': '50', 'project': ?project, 'cursor': ?cursor});
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return ConversationPage.fromJson(body as Map<String, dynamic>);
  }

  // Read a bounded raw slice independently of the history cursor. Never ask
  // for compact groups on this endpoint when resolving their contents.
  Future<List<TranscriptItem>> toolSlice(
    String id, {
    required bool archived,
    required int start,
    required int end,
  }) async {
    final path = archived ? 'archive' : 'items';
    final base = config.http('/api/conversations/${Uri.encodeComponent(id)}/$path');
    final result = <TranscriptItem>[];
    while (end > start) {
      final uri = base.replace(
        queryParameters: {'before': '$end', 'limit': '${end - start}', 'bounded_items': 'true'},
      );
      final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
      final page = TranscriptPage.fromJson(body as Map<String, dynamic>);
      if (page.items.isEmpty || page.itemStart < 0 || page.itemStart + page.items.length != end) {
        throw const FormatException('Invalid step page');
      }
      final rows = page.items.skip((start - page.itemStart).clamp(0, page.items.length));
      if (rows.any((row) => row is! ToolItem && row is! SummaryItem)) {
        throw const FormatException('Unexpected step');
      }
      result.insertAll(0, rows);
      end = page.itemStart;
    }
    return result;
  }

  Future<TranscriptPage> transcriptPage(String id, {required int before}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/items')
        .replace(
          queryParameters: {
            'before': '$before',
            'limit': '50',
            'bounded_items': 'true',
            'lazy_tools': 'true',
          },
        );
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return TranscriptPage.fromJson(body as Map<String, dynamic>);
  }

  Future<ConversationSummary?> conversationSummary(String id) async {
    final uri = config.http('/api/conversations/${Uri.encodeComponent(id)}/summary');
    try {
      final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
      return ConversationSummary.fromJson(body as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<ConversationSummary> branch(
    String id,
    int turn, {
    required bool regenerate,
    String? editedText,
    List<String>? keepAttachments,
  }) async {
    // Older servers fork even on retry. Never silently fall back to that behavior.
    final action = regenerate ? 'regenerate' : 'branch';
    final body = await _json(
      _http.post(
        config.http('/api/conversations/$id/$action'),
        headers: _headers,
        body: jsonEncode({
          'turn': turn,
          'regenerate': regenerate,
          'edited_text': ?editedText,
          'keep_attachments': ?keepAttachments,
        }),
      ),
    );
    return ConversationSummary.fromJson(body as Map<String, dynamic>);
  }

  Future<void> markConversationRead(String id, int seq) => _json(
    _http.post(
      config.http('/api/conversations/$id/read'),
      headers: _headers,
      body: jsonEncode({'result_seq': seq}),
    ),
  );

  Future<ArchiveList> archiveList({String query = '', String? cursor}) async {
    final uri = config
        .http('/api/conversations/archived')
        .replace(queryParameters: {'limit': '50', if (query.isNotEmpty) 'q': query, 'cursor': ?cursor});
    return ArchiveList.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<int> archiveCount({String? project, int? days}) async {
    final uri = config
        .http('/api/conversations/archived/count')
        .replace(queryParameters: {'project': ?project, if (days != null) 'days': '$days'});
    return await _json(_metadata(uri)) as int;
  }

  Future<TranscriptPage> archivedItems(String id, {int? before}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/archive')
        .replace(
          queryParameters: {
            'limit': '50',
            'bounded_items': 'true',
            'lazy_tools': 'true',
            if (before != null) 'before': '$before',
          },
        );
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return TranscriptPage.fromJson(body as Map<String, dynamic>);
  }

  Future<void> archiveConversation(String id) =>
      _json(_http.post(config.http('/api/conversations/$id/archive'), headers: _headers));

  Future<void> restoreConversation(String id) =>
      _json(_http.post(config.http('/api/conversations/$id/restore'), headers: _headers));

  Future<void> setArchiveDays(int days, int maxDeletions) => _json(
    _http.put(
      config.http('/api/conversations/retention'),
      headers: _headers,
      body: jsonEncode({'days': days, 'max_deletions': maxDeletions}),
    ),
  );

  Future<void> deleteConversation(String id) =>
      _json(_http.delete(config.http('/api/conversations/$id'), headers: _headers));

  /// Detailed, cumulative snapshots for one inspector. Reconnection replaces
  /// the snapshot; cancelling the subscription never stops the worker.
  Stream<SubagentRun> watchSubagent(String conversationId, String runId) {
    if (config.backend != null) return const Stream.empty();
    final uri = config.ws('/ws/subagents/$conversationId/$runId');
    late final StreamController<SubagentRun> controller;
    WebSocketChannel? socket;
    Timer? retry;
    var failures = 0;
    var cancelled = false;

    Future<void> connect() async {
      try {
        final channel = WebSocketChannel.connect(uri);
        socket = channel;
        await channel.ready.timeout(const Duration(seconds: 10));
        if (cancelled) return;
        await for (final data in channel.stream) {
          if (cancelled) return;
          final run = SubagentRun.fromJson(jsonDecode(data as String) as Map<String, dynamic>);
          if (run.id != runId) throw const FormatException();
          failures = 0;
          controller.add(run);
          if (!run.active) {
            unawaited(controller.close());
            return;
          }
        }
      } catch (_) {
        // Transport errors can contain the authenticated URL. Never surface it.
      } finally {
        unawaited(socket?.sink.close());
        socket = null;
      }
      if (cancelled) return;
      if (++failures > 3) {
        controller.addError(const ApiException(0, ChatConnection.disconnected));
        unawaited(controller.close());
      } else {
        retry = Timer(Duration(milliseconds: 500 * failures), connect);
      }
    }

    controller = StreamController<SubagentRun>(
      onListen: connect,
      onCancel: () {
        cancelled = true;
        retry?.cancel();
        unawaited(socket?.sink.close());
        socket = null;
      },
    );
    return controller.stream;
  }

  Future<void> stopSubagent(String id) =>
      _json(_http.post(config.http('/api/subagents/$id/stop'), headers: _headers));

  Future<int> unreadSchedules() async => await _json(_metadata(config.http('/api/schedules/unread'))) as int;
  Future<ScheduleIndex> schedules({String? id, String? q, String? state, String? cursor}) async {
    final uri = config
        .http('/api/schedules')
        .replace(queryParameters: {'id': ?id, 'q': ?q, 'state': ?state, 'cursor': ?cursor});
    return ScheduleIndex.fromJson(await _json(_metadata(uri)) as ScheduleJson);
  }

  Future<void> scheduleSettings(bool enabled, String access) => _json(
    _http.put(
      config.http('/api/schedules'),
      headers: _headers,
      body: jsonEncode({'enabled': enabled, 'access': access}),
    ),
  );
  Future<List<int>> previewSchedule(ScheduleJson trigger) async => (await _json(
    _http.post(config.http('/api/schedules/preview'), headers: _headers, body: jsonEncode(trigger)),
  ) as List).cast<int>();
  Future<String> createSchedule(ScheduleJson definition) async =>
      await _json(_http.post(config.http('/api/schedules'), headers: _headers, body: jsonEncode(definition)))
          as String;
  Future<void> changeSchedule(ScheduledTask task, String operation, [ScheduleJson? definition]) => _json(
    _http.post(
      config.http('/api/schedules/${task.id}'),
      headers: _headers,
      body: jsonEncode({'operation': operation, 'revision': task.revision, 'definition': definition}),
    ),
  );
  Future<List<ScheduleRun>> scheduleHistory(String id, {int? before, int limit = 30}) async => (await _json(
    _metadata(
      config
          .http('/api/schedules/$id')
          .replace(queryParameters: {'before': ?before?.toString(), 'limit': '$limit'}),
    ),
  ) as List).cast<ScheduleJson>().map(ScheduleRun.fromJson).toList();

  // Built-in notes

  Future<String> noteAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/features')))) as Map)['notes'] as String;
  Future<void> setNoteAccess(String value) => _json(
    _http.patch(config.http('/api/settings/features'), headers: _headers, body: jsonEncode({'notes': value})),
  );
  Uri _notes(String path, String? project, [int? revision]) => config
      .http('/api/notes$path')
      .replace(queryParameters: {'project_id': ?project, 'revision': ?revision?.toString()});
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async {
    final j = await _json(
      _http.post(
        _notes('/search', project),
        headers: _headers,
        body: jsonEncode({'query': query, 'offset': offset}),
      ),
      // This POST is a read. Invalidating notes here cancels the pending query.
      readOnly: true,
    ) as Map<String, dynamic>;
    return (
      (j['results'] as List).cast<Map<String, dynamic>>().map(Note.fromJson).toList(),
      j['has_more'] as bool,
    );
  }

  Future<Note> readNote(String id, String? project) async => Note.fromJson(
    await _json(_metadata(_notes('/${Uri.encodeComponent(id)}', project))) as Map<String, dynamic>,
  );
  Future<void> saveNote(String? project, Note? n, String title, String content) => _json(
    _http.post(
      _notes('', project),
      headers: _headers,
      body: jsonEncode({'id': ?n?.id, 'revision': ?n?.revision, 'title': title, 'content': content}),
    ),
  );
  Future<void> deleteNote(Note n) =>
      _json(_http.delete(_notes('/${n.id}', n.project, n.revision), headers: _headers));

  // Projects -------------------------------------------------------------------

  Future<ProjectPage> projectPage({String? cursor}) async {
    final uri = config.http('/api/projects').replace(queryParameters: {'limit': '100', 'cursor': ?cursor});
    final body = await _json(_http.get(uri, headers: _headers).timeout(const Duration(seconds: 10)));
    return ProjectPage.fromJson(body);
  }

  Future<Project?> projectById(String id) async {
    try {
      final json = await _json(_metadata(config.http('/api/projects/${Uri.encodeComponent(id)}')));
      return Project.fromJson(json as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  // Pickers and duplicate-folder checks need a complete directory on demand.
  // Publish it atomically, never a partial prefix after a failed refresh.
  Future<List<Project>> projects() async {
    final directory = <String, Project>{};
    final seen = <String>{};
    String? cursor;
    do {
      final page = await projectPage(cursor: cursor);
      for (final project in page.items) {
        directory[project.id] = project;
      }
      cursor = page.nextCursor;
      if (cursor != null && !seen.add(cursor)) throw const ApiException(500, 'Repeated project cursor');
    } while (cursor != null);
    return directory.values.toList();
  }

  Future<Project> createProject({
    required String name,
    required String env,
    required String path,
    bool createFolder = false,
  }) async => Project.fromJson(
    await _json(
      _http.post(
        config.http('/api/projects'),
        headers: _headers,
        body: jsonEncode({'name': name, 'env': env, 'path': path, 'create_folder': createFolder}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<Project> renameProject(String id, String name) async => Project.fromJson(
    await _json(
      _http.put(config.http('/api/projects/$id'), headers: _headers, body: jsonEncode({'name': name})),
    ) as Map<String, dynamic>,
  );

  Future<void> deleteProject(String id) =>
      _json(_http.delete(config.http('/api/projects/$id'), headers: _headers));

  Future<({List<String> paths, String? cursor, bool truncated})> searchDirs(
    String env,
    String query,
    bool hidden,
    String? cursor,
  ) async {
    final body = await _json(
      _http.get(
        config
            .http('/api/envs/$env/search-dirs')
            .replace(queryParameters: {'query': query, 'hidden': '$hidden', 'cursor': ?cursor}),
        headers: _headers,
      ),
    ) as Map<String, dynamic>;
    return (
      paths: (body['paths'] as List).cast<String>(),
      cursor: body['cursor'] as String?,
      truncated: body['truncated'] == true,
    );
  }

  Future<({List<String> names, int total})> envDirPage(
    String env,
    String path, {
    required int offset,
    required int limit,
    required bool hidden,
  }) async {
    final body = await _json(
      _http.get(
        config
            .http('/api/envs/$env/dir')
            .replace(
              queryParameters: {'path': path, 'offset': '$offset', 'limit': '$limit', 'hidden': '$hidden'},
            ),
        headers: _headers,
      ),
    );
    if (body is List) {
      // Older servers and the demo transport return the original complete listing.
      final names = [
        for (final e in body.cast<Map<String, dynamic>>())
          if (hidden || (e['hidden'] != true && !(e['name'] as String).startsWith('.'))) e['name'] as String,
      ];
      return (names: names.skip(offset).take(limit).toList(), total: names.length);
    }
    final page = body as Map<String, dynamic>;
    return (names: (page['names'] as List).cast<String>(), total: page['total'] as int);
  }

  /// Sub-folders of [path] in an environment (for choosing a project folder).
  Future<List<String>> envDirs(String env, String path, {Set<String>? hiddenNames}) async {
    final body = await _json(
      _http.get(
        config.http('/api/envs/$env/dir').replace(queryParameters: {'path': path}),
        headers: _headers,
      ),
    );
    final entries = (body as List).cast<Map<String, dynamic>>();
    hiddenNames?.addAll(entries.where((e) => e['hidden'] == true).map((e) => e['name'] as String));
    return [for (final e in entries) e['name'] as String];
  }

  // Settings -------------------------------------------------------------------

  /// Setup codes authorize these calls only until the server is configured.
  Map<String, dynamic>? _setup(String? code) =>
      code == null ? null : {'setup_code': code, 'setup_ticket': ?setupTicket};

  Future<Uri> startAccount(String vendor, {String? setupCode}) async {
    final body = await _json(
      _http.post(
        config.http('/api/llm/connections/account/$vendor/start'),
        headers: _headers,
        body: jsonEncode({'setup': ?_setup(setupCode)}),
      ),
    ) as Map<String, dynamic>;
    final url = Uri.parse(body['url'] as String);
    if (url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.hasPort && url.port != 443 ||
        !(vendor == 'codex'
            ? url.host == 'auth.openai.com'
            : const {'claude.ai', 'console.anthropic.com', 'platform.claude.com'}.contains(url.host))) {
      throw const FormatException('Invalid provider sign-in URL');
    }
    return url;
  }

  /// Authenticates and lists models without saving anything. [replace] names
  /// the saved connection the draft is for; [keepCredentials] reuses its
  /// secrets while its endpoint and authentication stay the same.
  Future<ConnectionDraft> checkConnection(
    LlmConnection connection, {
    String? setupCode,
    String? replace,
    bool keepCredentials = false,
  }) async => ConnectionDraft.fromJson(
    await _json(
      _http.post(
        config.http('/api/llm/connections/check'),
        headers: _headers,
        body: jsonEncode({
          'setup': ?_setup(setupCode),
          'replace': ?replace,
          if (keepCredentials) 'keep_credentials': true,
          'connection': connection.toJson(),
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Uri _providers([String suffix = '']) => config.http('/api/settings/providers$suffix');
  Future<LlmProviders> providers() async =>
      LlmProviders.fromJson(await _json(_metadata(_providers())) as Map<String, dynamic>);

  Future<LlmProviders> saveConnection(String draftId, {String? name, String? defaultModel}) async =>
      LlmProviders.fromJson(
        await _json(
          _http.post(
            _providers(),
            headers: _headers,
            body: jsonEncode({'draft_id': draftId, 'name': ?name, 'default_model': ?defaultModel}),
          ),
        ) as Map<String, dynamic>,
      );

  /// Omitted values stay as they are; an empty map clears it.
  Future<LlmProviders> updateProvider(
    String id, {
    String? name,
    String? codexVersion,
    Map<String, int>? modelInputOverrides,
    Map<String, int>? modelOutputOverrides,
    Map<String, int>? modelOverrides,
    Map<String, String>? modelEfforts,
    String? draftId,
  }) async => LlmProviders.fromJson(
    await _json(
      _http.patch(
        _providers('/$id'),
        headers: _headers,
        body: jsonEncode({
          'name': ?name,
          'model_input_overrides': ?modelInputOverrides,
          'model_output_overrides': ?modelOutputOverrides,
          'model_overrides': ?modelOverrides?.map((id, window) => MapEntry(id, {'context_window': window})),
          'model_efforts': ?modelEfforts,
          'codex_version': ?codexVersion,
          'draft_id': ?draftId,
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Future<LlmProviders> deleteProvider(String id) async => LlmProviders.fromJson(
    await _json(_http.delete(_providers('/$id'), headers: _headers)) as Map<String, dynamic>,
  );

  /// The model new chats start with, and the one a chat moves to when its
  /// provider is removed.
  Future<LlmProviders> setDefaultModel(String id, String model) async => LlmProviders.fromJson(
    await _json(
      _http.put(
        _providers('/default'),
        headers: _headers,
        body: jsonEncode({'provider': id, 'model': model}),
      ),
    ) as Map<String, dynamic>,
  );
  Future<List<String>> providerModels(String id) async =>
      (await _json(_http.get(_providers('/$id/models'), headers: _headers)) as List).cast<String>();

  Future<ModelOptions> modelOptions(String id, String model) async => ModelOptions.fromJson(
    await _json(
      _http.get(_providers('/$id/options').replace(queryParameters: {'model': model}), headers: _headers),
    ) as Map<String, dynamic>,
  );

  Future<void> resetBrowserProfile(String profile, {required bool unlink}) => _json(
    _http.post(
      config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}/reset'),
      headers: _headers,
      body: jsonEncode({'unlink': unlink}),
    ),
  );
  Future<void> deleteBrowserProfile(String profile) => _json(
    _http.delete(config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}'), headers: _headers),
  );

  /// Saves the name and description together. [previous] is the profile as it
  /// was when the edit began.
  Future<void> updateBrowserProfile(
    BrowserProfile previous, {
    required String name,
    required String description,
  }) => _json(
    _http.put(
      config.http('/api/browser/profiles/${Uri.encodeComponent(previous.id)}'),
      headers: _headers,
      body: jsonEncode({
        'name': name,
        'description': description,
        'previous_name': previous.name,
        'previous_description': previous.description,
      }),
    ),
  );
  Future<void> unlinkBrowserLogin(String profile, String id) => _json(
    _http.delete(
      config.http('/api/browser/profiles/${Uri.encodeComponent(profile)}/logins/${Uri.encodeComponent(id)}'),
      headers: _headers,
    ),
  );
  Future<BrowserProfile> addBrowserProfile(String name, {String description = ''}) async {
    final added = await _json(
      _http.post(
        config.http('/api/browser/profiles'),
        headers: _headers,
        body: jsonEncode({'name': name, 'description': description}),
      ),
    );
    return BrowserProfile.fromJson(added as Map<String, dynamic>);
  }

  Future<List<BrowserProfile>> browserProfiles() async => [
    for (final profile in await _json(_metadata(config.http('/api/browser/profiles'))) as List)
      BrowserProfile.fromJson(profile),
  ];

  Future<List<BrowserTab>> browserTabs(String id) async =>
      (await _json(_metadata(config.http('/api/conversations/$id/browser'))) as List)
          .map((e) => BrowserTab.fromJson(e))
          .toList();
  Future<Uint8List> browserPreview(String id, String tab) async => base64Decode(
    (await _json(_metadata(config.http('/api/conversations/$id/browser/$tab'))) as Map)['jpeg_base64'],
  );
  Future<void> takeBrowser(String id, String tab) =>
      _json(_http.post(config.http('/api/conversations/$id/browser/$tab'), headers: _headers));

  Future<List<SecretInfo>> secrets() async {
    final body = await _json(_metadata(config.http('/api/vault/secrets')));
    // Older servers also return browser storage in the Vault listing.
    return (body as List)
        .cast<Map<String, dynamic>>()
        .where((e) => e['kind'] != 'browser_state')
        .map(SecretInfo.fromJson)
        .toList();
  }

  Uri _secretWrite(SecretInfo secret) => config
      .http('/api/vault/secrets/${Uri.encodeComponent(secret.id)}')
      .replace(
        queryParameters: {
          'expected_updated_at': (secret.updatedAt.millisecondsSinceEpoch ~/ 1000).toString(),
        },
      );

  Future<SecretInfo> createSecret({
    required String kind,
    required String name,
    required List<String> origins,
    required Map<String, String> fields,
  }) async => SecretInfo.fromJson(
    await _json(
      _http.post(
        config.http('/api/vault/secrets'),
        headers: _headers,
        body: jsonEncode({'kind': kind, 'name': name, 'origins': origins, 'fields': fields}),
      ),
    ) as Map<String, dynamic>,
  );

  /// A rename must never need to read or retransmit any stored value.
  Future<SecretInfo> updateSecret(
    SecretInfo secret, {
    required String name,
    List<String>? origins,
    Map<String, String>? fields,
  }) async {
    final uri = _secretWrite(secret);
    final request = fields == null && origins == null
        ? _http.patch(uri, headers: _headers, body: jsonEncode({'name': name}))
        : _http.put(
            uri,
            headers: _headers,
            body: jsonEncode({
              'kind': secret.kind,
              'name': name,
              'origins': origins ?? secret.origins,
              'fields': fields ?? <String, String>{},
            }),
          );
    return SecretInfo.fromJson(await _json(request) as Map<String, dynamic>);
  }

  Future<List<SecretUsage>> secretUsage(String id) async {
    final uri = config.http('/api/vault/secrets/${Uri.encodeComponent(id)}/usage');
    final uses = await _json(_metadata(uri)) as List;
    return [for (final use in uses) SecretUsage(use['kind'] as String, use['name'] as String)];
  }

  Future<void> removeSecret(SecretInfo secret) =>
      _json(_http.delete(_secretWrite(secret), headers: _headers));

  Uri _capsulePath(String id, String suffix) =>
      config.http('/api/capsules/${Uri.encodeComponent(id)}/$suffix');
  Future<CapsuleAccess> capsuleAccess(String id) async =>
      CapsuleAccess.fromJson(await _json(_metadata(_capsulePath(id, 'access'))) as Map<String, dynamic>);
  Future<CapsuleAccess> saveCapsuleAccess(String id, CapsuleAccess access) async => CapsuleAccess.fromJson(
    await _json(_http.put(_capsulePath(id, 'access'), headers: _headers, body: jsonEncode(access.toJson())))
        as Map<String, dynamic>,
  );

  Future<List<CapsuleVersion>> capsuleHistory(String id) async {
    final list = await _json(_metadata(_capsulePath(id, 'history')));
    if (list is! List) throw const FormatException('Invalid capsule history');
    return list.map(CapsuleVersion.fromJson).toList();
  }

  Future<CapsuleSource> capsuleSource(String id, int revision) async =>
      CapsuleSource.fromJson(await _json(_metadata(_capsulePath(id, 'source?revision=$revision'))));
  Future<CapsuleSummary> importCapsule(String sourceJson) async => CapsuleSummary.fromJson(
    await _json(
      _http.post(config.http('/api/capsules/-/import'), headers: _headers, body: utf8.encode(sourceJson)),
    ),
  );
  Future<CapsuleSummary> updateCapsuleMetadata(
    CapsuleSummary card, {
    required String title,
    required String description,
    required String icon,
    required String color,
  }) async => CapsuleSummary.fromJson(
    await _json(
      _http.post(
        _capsulePath(card.id, 'manage'),
        headers: _headers,
        body: jsonEncode({
          'op': 'metadata',
          'revision': card.revision,
          'title': title,
          'description': description,
          'icon': icon,
          'color': color,
        }),
      ),
    ),
  );

  Future<CapsuleSummary?> manageCapsule(
    CapsuleSummary card,
    String op, {
    String? title,
    int? sourceRevision,
  }) async {
    final result = await _json(
      _http.post(
        _capsulePath(card.id, 'manage'),
        headers: _headers,
        body: jsonEncode({
          'op': op,
          'revision': card.revision,
          'title': ?title,
          'source_revision': ?sourceRevision,
        }),
      ),
    );
    return op == 'delete' ? null : CapsuleSummary.fromJson(result);
  }

  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async {
    final uri = config
        .http('/api/capsules/-/library')
        .replace(
          queryParameters: id == null
              ? {'limit': '48', if (q.isNotEmpty) 'q': q, 'cursor': ?cursor}
              : {'id': id},
        );
    final data = await _json(_metadata(uri));
    final page = CapsulePage.fromJson(data);
    if (id != null && (page.nextCursor != null || page.items.any((item) => item.id != id))) {
      throw const FormatException('Unexpected capsule lookup result');
    }
    return page;
  }

  Future<List<CapsuleSummary>> toolCapsules() async {
    final uri = config.http('/api/capsules/-/library').replace(queryParameters: {'tools': 'true'});
    final rows = await _json(_metadata(uri));
    if (rows is! List) throw const FormatException('Invalid tool list');
    return rows.map(CapsuleSummary.fromJson).toList();
  }

  Future<void> setCapsulePermissions(CapsuleSummary card, {required bool browser}) => _json(
    _http.put(
      _capsulePath(card.id, 'permissions'),
      headers: _headers,
      body: jsonEncode({'revision': card.revision, 'browser': browser}),
    ),
  );

  /// Starts or joins the single run for this capsule. Never resend a forced
  /// request after a lost answer; read the status instead.
  Future<RefreshStatus> refreshCapsule(String id, {required int revision, required bool force}) async =>
      RefreshStatus.fromJson(
        await _json(
          _http.post(
            _capsulePath(id, 'refresh'),
            headers: _headers,
            body: jsonEncode({'revision': revision, 'force': force}),
          ),
          limit: const Duration(seconds: 30),
        ),
      );

  Future<RefreshStatus> capsuleRefreshStatus(String id, int revision) async =>
      RefreshStatus.fromJson(await _json(_metadata(_capsulePath(id, 'refresh?revision=$revision'))));

  /// A view backend may run as long as a chat tool. Leave the server time to
  /// answer with its own timeout first.
  static const viewLimit = Duration(minutes: 10, seconds: 30);

  Future<CapsuleBundle> capsuleBundle(CapsuleSummary card) async {
    final uri = config.http(
      '/api/capsules/${Uri.encodeComponent(card.id)}/browser?revision=${card.revision}',
    );
    final bundle = CapsuleBundle.fromJson(await _json(_metadata(uri)));
    if (bundle.revision != card.revision) throw const FormatException('Unexpected capsule revision');
    return bundle;
  }

  Future<CapsuleHttpOutput> capsuleHttp(
    String id, {
    required int revision,
    required CapsuleRequest request,
    bool browser = false,
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/${browser ? 'browser' : 'http'}'),
        headers: _headers,
        body: jsonEncode({'revision': revision, 'request': request.toJson(), if (browser) 'stream': true}),
      ),
      readOnly: request.method == 'GET',
      limit: viewLimit,
    );
    final output = CapsuleHttpOutput.fromJson(data);
    if (output.revision != revision) throw const FormatException('Unexpected capsule revision');
    return output;
  }

  Future<({bool done, String chunk})> capsuleBrowserStream(
    String id, {
    required String stream,
    required int revision,
    required int part,
    required bool cancel,
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/browser/stream'),
        headers: _headers,
        body: jsonEncode({'stream': stream, 'revision': revision, 'part': part, 'cancel': cancel}),
      ),
      readOnly: true,
      limit: viewLimit,
    );
    return switch (data) {
      {'done': bool done, 'chunk': String chunk} => (done: done, chunk: chunk),
      _ => throw const FormatException('Invalid capsule stream response'),
    };
  }

  Future<CapsuleView> runCapsule(
    String id, {
    required int revision,
    Map<String, String> fields = const {},
  }) async {
    final data = await _json(
      _http.post(
        config.http('/api/capsules/${Uri.encodeComponent(id)}/run'),
        headers: _headers,
        body: jsonEncode({'revision': revision, 'fields': fields}),
      ),
      readOnly: fields.isEmpty,
      limit: viewLimit,
    );
    final view = CapsuleView.fromJson(data);
    if (view.revision != revision) throw const FormatException('Unexpected capsule revision');
    return view;
  }

  Future<List<String>> capsules() async =>
      (await _json(_metadata(config.http('/api/capsules'))) as List).cast<String>();
  Uri _capsule(String name, [String suffix = '']) =>
      config.http('/api/capsules/${Uri.encodeComponent(name)}$suffix');
  Future<Map<String, dynamic>> capsuleInfo(String name) async =>
      await _json(_metadata(_capsule(name))) as Map<String, dynamic>;
  Future<List<String>> capsuleTools(String name) async {
    final manifest = (await capsuleInfo(name))['manifest'];
    final tools = manifest is Map ? manifest['tools'] : null;
    return tools is Map ? tools.keys.cast<String>().toList() : [];
  }

  Future<void> saveCapsuleSources(String name, int revision, String sourceId, Map<String, String> files) =>
      _json(
        _http.put(
          _capsule(name, '/sources'),
          headers: _headers,
          body: jsonEncode({'revision': revision, 'source_id': sourceId, 'files': files}),
        ),
      );
  Future<void> uninstallCapsule(String name) => _json(_http.delete(_capsule(name), headers: _headers));

  Future<GalleryPage> conversationFiles(String id, {String? around, String? cursor, int? limit}) async {
    final uri = config
        .http('/api/conversations/${Uri.encodeComponent(id)}/files')
        .replace(queryParameters: {'around': ?around, 'cursor': ?cursor, 'limit': ?limit?.toString()});
    return GalleryPage.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<FileTransfer> fileDetail(String id) async => FileTransfer.fromJson(
    await _json(_metadata(config.http('/api/files/${Uri.encodeComponent(id)}'))) as Map<String, dynamic>,
  );

  Future<FileTimeline> fileTimeline() => filePage();
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) async {
    final uri = config
        .http('/api/files')
        .replace(
          queryParameters: {
            if (search.q.isNotEmpty) 'q': search.q,
            if (search.filters.isNotEmpty) 'filters': search.filters,
            if (search.deletedLabel.isNotEmpty) 'deleted_label': search.deletedLabel,
            if (summary) 'summary': 'true',
            'cursor': ?cursor,
            'limit': ?limit?.toString(),
          },
        );
    return FileTimeline.fromJson(await _json(_metadata(uri)) as Map<String, dynamic>);
  }

  Future<void> setRetention(int days) => _json(
    _http.put(config.http('/api/files/retention'), headers: _headers, body: jsonEncode({'days': days})),
  );
  Future<void> keepFile(String id, bool kept) =>
      _json(_http.put(config.http('/api/files/$id'), headers: _headers, body: jsonEncode({'kept': kept})));
  Future<void> deleteFile(String id) => _json(_http.delete(config.http('/api/files/$id'), headers: _headers));

  Future<ChatAttachment> uploadAttachment(String name, List<int> bytes) async {
    final uri = config.http('/api/attachments').replace(queryParameters: {'name': name});
    final result = await _json(
      _http.post(uri, headers: {..._headers, 'content-type': 'application/octet-stream'}, body: bytes),
    );
    return ChatAttachment.fromJson(result as Map<String, dynamic>);
  }

  Future<void> discardAttachment(String id) =>
      _json(_http.delete(config.http('/api/attachments/$id'), headers: _headers));
  // Keep credentials inside CoreApi, including when previewing media.
  Future<http.Response> fileRange({required String attachment, required int end}) async {
    final uri = config.http('/api/attachments/$attachment');
    final response = await _http.get(uri, headers: {..._headers, 'Range': 'bytes=0-$end'});
    if (response.statusCode >= 400) {
      throw ApiException(response.statusCode, currentMessages.coreDownloadFailed);
    }
    return response;
  }

  Future<Uint8List?> attachmentThumbnail(String id) async {
    if (config.backend != null) return null;
    const maxBytes = 512 * 1024;
    final abort = Completer<void>();
    final deadline = Timer(const Duration(seconds: 15), abort.complete);
    try {
      final request =
          http.AbortableRequest(
              'GET',
              config.http('/api/attachments/${Uri.encodeComponent(id)}/thumbnail'),
              abortTrigger: abort.future,
            )
            ..followRedirects = false
            ..headers.addAll(_headers);
      final response = await _http.send(request);
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (response.statusCode != 200 ||
            response.headers['content-type'] != 'image/png' ||
            data.length + chunk.length > maxBytes) {
          return null;
        }
        data.add(chunk);
      }
      final bytes = data.takeBytes();
      if (bytes.length < 33 || (response.contentLength != null && response.contentLength != bytes.length)) {
        return null;
      }
      final header = ByteData.sublistView(bytes);
      if (header.getUint32(0) != 0x89504e47 ||
          header.getUint32(4) != 0x0d0a1a0a ||
          header.getUint32(8) != 13 ||
          header.getUint32(12) != 0x49484452 ||
          header.getUint32(16) == 0 ||
          header.getUint32(16) > 320 ||
          header.getUint32(20) == 0 ||
          header.getUint32(20) > 320) {
        return null;
      }
      return bytes;
    } catch (_) {
      // Older servers and removed or unsupported files have no preview.
      return null;
    } finally {
      deadline.cancel();
    }
  }

  Future<List<int>> attachmentBytes(String id) async {
    final result = await _http.get(config.http('/api/attachments/$id'), headers: _headers);
    if (result.statusCode >= 400) throw ApiException(result.statusCode, currentMessages.coreDownloadFailed);
    return result.bodyBytes;
  }

  Future<List<SkillSummary>> skills() async {
    final body = await _json(_metadata(config.http('/api/skills')));
    return (body as List).map((e) => SkillSummary.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<SkillDetail> skill(String id) async =>
      SkillDetail.fromJson(await _json(_metadata(config.http('/api/skills/$id'))) as Map<String, dynamic>);

  Future<SkillDetail> saveSkill({
    String? revision,
    String? metadata,
    String? id,
    required String name,
    required String description,
    required String body,
    required bool enabled,
    required List<SkillFileData> files,
    List<String>? directories,
  }) async {
    final payload = jsonEncode({
      'name': name,
      'description': description,
      'body': body,
      'enabled': enabled,
      'files': [for (final f in files) f.toJson()],
      'directories': ?directories,
      'revision': ?revision,
      'metadata': ?metadata,
    });
    final req = id == null
        ? _http.post(config.http('/api/skills'), headers: _headers, body: payload)
        : _http.put(config.http('/api/skills/$id'), headers: _headers, body: payload);
    return SkillDetail.fromJson(await _json(req) as Map<String, dynamic>);
  }

  Future<void> setSkillEnabled(String id, bool enabled) => _json(
    _http.put(
      config.http('/api/skills/$id/enabled'),
      headers: _headers,
      body: jsonEncode({'enabled': enabled}),
    ),
  );

  Future<void> deleteSkill(String id) =>
      _json(_http.delete(config.http('/api/skills/$id'), headers: _headers));

  Future<SkillDetail> importSkill(List<int> zip) async => SkillDetail.fromJson(
    await _json(
      _http.post(
        config.http('/api/skills/import'),
        headers: {..._headers, 'content-type': 'application/zip'},
        body: zip,
      ),
    ) as Map<String, dynamic>,
  );

  /// The zip bytes of a skill.
  Future<List<int>> exportSkill(String id) async {
    final resp = await _http.get(config.http('/api/skills/$id/export'), headers: _headers);
    if (resp.statusCode >= 400) throw ApiException(resp.statusCode, currentMessages.coreExportFailed);
    return resp.bodyBytes;
  }

  /// `read` or `read_write`.
  Future<String> skillAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/skills')))) as Map<String, dynamic>)['access']
          as String;

  Future<void> setSkillAccess(String access) => _json(
    _http.put(config.http('/api/settings/skills'), headers: _headers, body: jsonEncode({'access': access})),
  );

  // MCP ------------------------------------------------------------------------

  Future<List<McpServerInfo>> mcpServers() async {
    final body = await _json(_metadata(config.http('/api/mcp')));
    return (body as List).map((e) => McpServerInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<McpServerInfo> mcpServer(String id) async => McpServerInfo.fromJson(
    await _json(_http.get(config.http('/api/mcp/$id'), headers: _headers)) as Map<String, dynamic>,
  );

  /// [token] goes to the vault on the server and is never returned.
  Future<McpServerInfo> addMcpServer({
    required String title,
    required String url,
    required String auth,
    String? token,
    String? secretId,
    String? header,
    String? scheme,
  }) async => McpServerInfo.fromJson(
    await _json(
      _http.post(
        config.http('/api/mcp'),
        headers: _headers,
        body: jsonEncode({
          'title': title,
          'url': url,
          'auth': auth,
          'token': ?token,
          'secret_id': ?secretId,
          'auth_header': ?header,
          'auth_scheme': ?scheme,
        }),
      ),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> setMcpToken(String id, String token) async => McpServerInfo.fromJson(
    await _json(
      _http.put(config.http('/api/mcp/$id/token'), headers: _headers, body: jsonEncode({'token': token})),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> setMcpEnabled(String id, bool enabled) async => McpServerInfo.fromJson(
    await _json(
      _http.put(
        config.http('/api/mcp/$id/enabled'),
        headers: _headers,
        body: jsonEncode({'enabled': enabled}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<McpServerInfo> refreshMcp(String id) async => McpServerInfo.fromJson(
    await _json(_http.post(config.http('/api/mcp/$id/refresh'), headers: _headers)) as Map<String, dynamic>,
  );

  Future<void> deleteMcp(String id) => _json(_http.delete(config.http('/api/mcp/$id'), headers: _headers));

  /// The sign-in URL to open in a browser.
  Future<String> connectMcp(String id) async =>
      ((await _json(_http.post(config.http('/api/mcp/$id/connect'), headers: _headers)))
              as Map<String, dynamic>)['authorize_url']
          as String;

  /// `use` or `manage`.
  Future<String> mcpAccess() async =>
      ((await _json(_metadata(config.http('/api/settings/mcp')))) as Map<String, dynamic>)['access']
          as String;

  Future<void> setMcpAccess(String access) => _json(
    _http.put(config.http('/api/settings/mcp'), headers: _headers, body: jsonEncode({'access': access})),
  );

  // Policy ---------------------------------------------------------------------

  Future<ToolPolicy> policy() async => ToolPolicy.fromJson(
    await _json(_metadata(config.http('/api/settings/policy'))) as Map<String, dynamic>,
  );

  Future<List<PolicyTool>> policyTools() async => [
    for (final t in await _json(_metadata(config.http('/api/settings/policy/tools'))) as List)
      PolicyTool.fromJson(t as Map<String, dynamic>),
  ];

  Future<ToolPolicy> savePolicy(ToolPolicy p) async => ToolPolicy.fromJson(
    await _json(
      _http.put(config.http('/api/settings/policy'), headers: _headers, body: jsonEncode(p.toJson())),
    ) as Map<String, dynamic>,
  );

  // Environments ---------------------------------------------------------------

  Future<List<EnvInfo>> envs() async {
    final body = await _json(_metadata(config.http('/api/envs')));
    return (body as List).map((e) => EnvInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<LocalMcpConfig> envMcp(String env) async => LocalMcpConfig.fromJson(
    await _json(_http.get(config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'), headers: _headers))
        as Map<String, dynamic>,
  );

  /// Changed or refreshed servers are started and tested before saving.
  /// [allowErrors] keeps a failing changed server with its error instead of rejecting.
  Future<LocalMcpConfig> updateEnvMcp(
    String env, {
    Map<String, dynamic> set = const {},
    List<String> remove = const [],
    List<String> refresh = const [],
    bool allowErrors = false,
  }) async => LocalMcpConfig.fromJson(
    await _json(
      _http
          .patch(
            config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'),
            headers: _headers,
            body: jsonEncode({'set': set, 'remove': remove, 'refresh': refresh, 'allow_errors': allowErrors}),
          )
          // Each tested server may take up to 15 seconds.
          .timeout(Duration(seconds: 45 + 15 * ((set.length + refresh.length + 3) ~/ 4))),
    ) as Map<String, dynamic>,
  );

  /// Never downgrade to a normal set: older environments would run the command.
  Future<LocalMcpConfig> saveDisabledMcp(
    String env, {
    required Map<String, dynamic> set,
    List<String> remove = const [],
  }) async {
    if (set.isEmpty || set.values.any((v) => v is! Map || v['enabled'] != false)) {
      throw ArgumentError('Disabled entries required');
    }
    final saved = LocalMcpConfig.fromJson(
      await _json(
        _http
            .patch(
              config.http('/api/envs/${Uri.encodeComponent(env)}/mcp'),
              headers: _headers,
              body: jsonEncode({
                'save_disabled': {'set': set, 'remove': remove},
              }),
            )
            .timeout(const Duration(seconds: 45)),
      ) as Map<String, dynamic>,
    );
    if (!saved.supportsDisabledSave ||
        remove.any(saved.servers.containsKey) ||
        set.entries.any(
          (entry) => !const DeepCollectionEquality().equals(saved.servers[entry.key], entry.value),
        )) {
      throw const ApiException(409, 'Disabled configuration was not confirmed');
    }
    return saved;
  }

  Future<String> envHome(String name) async =>
      await _json(_http.get(config.http('/api/envs/$name/home'), headers: _headers)) as String;

  Future<CreatedEnv> createEnv({required String name, WslOrigin? wsl}) async {
    final body = await _json(
      _http.post(
        config.http('/api/envs'),
        headers: _headers,
        body: jsonEncode({'name': name, if (wsl != null) 'wsl': wsl.toJson()}),
      ),
    ) as Map<String, dynamic>;
    return CreatedEnv(EnvInfo.fromJson(body['env'] as Map<String, dynamic>), body['pairing_token'] as String);
  }

  Future<EnvInfo> setEnvDetails(String name, String displayName, String description) async =>
      EnvInfo.fromJson(
        await _json(
          _http.put(
            config.http('/api/envs/$name'),
            headers: _headers,
            body: jsonEncode({'display_name': displayName, 'description': description}),
          ),
        ) as Map<String, dynamic>,
      );

  Future<EnvInfo> setEnvEnabled(String name, bool enabled) async => EnvInfo.fromJson(
    await _json(
      _http.put(
        config.http('/api/envs/$name/enabled'),
        headers: _headers,
        body: jsonEncode({'enabled': enabled}),
      ),
    ) as Map<String, dynamic>,
  );

  Future<void> deleteEnv(String name) =>
      _json(_http.delete(config.http('/api/envs/$name'), headers: _headers));

  Future<Object?> _json(Future<http.Response> request, {bool readOnly = false, Duration? limit}) => _observed(
    () =>
        _decode(request, readOnly: readOnly, limit: limit ?? (readOnly ? const Duration(seconds: 15) : null)),
  );

  Future<T> _observed<T>(Future<T> Function() read) async {
    try {
      final result = await read();
      onSuccess?.call();
      return result;
    } on ApiException catch (e) {
      if (e.connectionFailure) onFailure?.call(e);
      rethrow;
    }
  }

  Future<Object?> _decode(
    Future<http.Response> request, {
    required bool readOnly,
    required Duration? limit,
  }) async {
    final http.Response resp;
    try {
      resp = await (limit == null ? request : request.timeout(limit));
    } catch (e) {
      throw ApiException(0, currentMessages.errorServerUnreachable(e.toString()));
    }
    if (resp.statusCode >= 400) {
      var message = 'HTTP ${resp.statusCode}';
      String? code;
      try {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        message = body['error'] as String;
        code = body['code'] as String?;
      } catch (_) {}
      throw ApiException(
        resp.statusCode,
        currentMessages.serverError(message),
        expired: code == null && resp.statusCode == 401 && message == 'session expired; sign in again',
        code: code,
      );
    }
    final sent = resp.request;
    if (!readOnly && sent != null && const {'POST', 'PUT', 'PATCH', 'DELETE'}.contains(sent.method)) {
      onMutation?.call(sent.url);
    }
    if (resp.body.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(resp.bodyBytes));
    } on FormatException {
      throw ApiException(0, currentMessages.coreTheServerDidNotAnswerLikeAn);
    }
  }
}
