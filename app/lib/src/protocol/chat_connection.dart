part of '../core_client.dart';

/// Session-level notifications are independent of the transcript being streamed.
abstract interface class ChatObserver {
  void conversationsChanged();
  void runningChanged(String? id);
  String? sendError(String id);
}

class ChatConnection {
  factory ChatConnection(CoreConfig config, {void Function()? onReceive}) =>
      config.backend?.chat(config, onReceive) ?? ChatConnection.transport(config, onReceive: onReceive);
  ChatConnection.transport(this.config, {this.onReceive});
  final void Function()? onReceive;
  void ping() => _channel?.sink.add(jsonEncode({'type': 'ping'}));

  /// Message of the [CoreError] emitted when the socket closes.
  static const disconnected = 'disconnected from the server';

  final CoreConfig config;
  ChatObserver? get _observer => config.chatObserver;
  String? _openId;
  bool _opening = false;
  WebSocketChannel? _channel;
  final _events = StreamController<CoreEvent>.broadcast();

  Stream<CoreEvent> get events => _events.stream;

  Future<void> connect() async {
    const options = {
      'compact_runs': 'true',
      'paged_items': 'true',
      'lazy_tools': 'true',
      'bounded_items': 'true',
    };
    final connect = config.connectClient;
    final WebSocketChannel channel;
    if (connect != null) {
      channel = connect.openSocket(Uri(path: '/ws', queryParameters: options).toString());
    } else {
      final uri = config.ws('/ws');
      channel = WebSocketChannel.connect(uri.replace(queryParameters: {...uri.queryParameters, ...options}));
    }
    _channel = channel;
    await channel.ready;
    if (_events.isClosed) return;
    channel.stream.listen(
      (data) {
        if (_events.isClosed) return;
        onReceive?.call();
        final json = jsonDecode(data as String) as Map<String, dynamic>;
        if (json['type'] == 'subagent_batch') {
          // Register every queued sibling in order in the same socket callback.
          for (final run in json['runs'] as List) {
            _events.add(SubagentEvent(SubagentRun.fromJson(run as Map<String, dynamic>), insert: true));
          }
          return;
        }
        if (json['type'] == 'pong') return;
        if (json['type'] == 'conversations_changed') {
          _observer?.conversationsChanged();
          return;
        }
        if (_opening && json['type'] == 'error') {
          // An archive may have occurred while this socket was offline.
          _observer?.conversationsChanged();
        }
        final event = CoreEvent.fromJson(json);
        switch (event) {
          case Opened(:final id, :final running) when id == _openId:
            _opening = false;
            _observer?.runningChanged(running ? id : null);
          case Created(:final conversation) when _openId == null:
            _openId = conversation.id;
            _observer?.runningChanged(_openId);
          case TurnActivity():
            _observer?.runningChanged(_openId);
          case TurnDone() || CommandResult() || CoreError():
            _observer?.runningChanged(null);
          default:
            break;
        }
        _events.add(event);
      },
      onError: (Object e) {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
      onDone: () {
        if (!_events.isClosed) _events.add(const CoreError(disconnected));
      },
    );
  }

  /// Switches to a conversation; null starts a new one, in [project] when
  /// given.
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    _openId = id;
    _opening = id != null;
    _channel?.sink.add(
      jsonEncode({
        'type': 'open',
        'queue': true,
        'id': id,
        'project': project,
        'request_id': requestId,
        'selection': ?selection?.toJson(),
      }),
    );
  }

  // The route can still display the old composer until the next frame.
  bool _canSend() {
    final id = _openId;
    if (id == null) return true;
    final error = _opening ? currentMessages.errorConversation : _observer?.sendError(id);
    if (error == null) return true;
    _events.add(CoreError(error));
    return false;
  }

  void execute(ChatCommand command, String instructions, ModelSelection? selection, {Goal? replaceGoal}) {
    if (!_canSend()) return;
    final action = command == ChatCommand.goal ? GoalAction.parse(instructions) : null;
    if (action == null || action == GoalAction.resume) _observer?.runningChanged(_openId);
    _channel?.sink.add(
      jsonEncode({
        'type': 'execute_command',
        'selection': ?selection?.toJson(),
        'command': command.toJson(instructions, replaceGoal: replaceGoal),
      }),
    );
  }

  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) {
    if (!_canSend()) return;
    _observer?.runningChanged(_openId);
    _channel?.sink.add(
      jsonEncode({
        'type': 'user_message',
        'text': text,
        'selection': ?selection?.toJson(),
        if (attachments.isNotEmpty) ..._attachmentFields(attachments),
      }),
    );
  }

  void queueAdd(QueuedMessage message) {
    final id = _openId;
    final error = _opening || id == null ? currentMessages.errorConversation : _observer?.sendError(id);
    if (error != null) {
      _events.add(QueueAck(message.id, error));
      return;
    }
    _channel?.sink.add(jsonEncode(message.toJson()));
  }

  void queueChange(QueueChange change) => _channel?.sink.add(jsonEncode(change.toJson()));

  void stop() => _channel?.sink.add(jsonEncode({'type': 'stop'}));

  /// Asks for the open conversation's context usage with [selection] (or its
  /// own model). The answer arrives as a [ContextUsage] event.
  void usage({required int requestId, ModelSelection? selection}) => _channel?.sink.add(
    jsonEncode({'type': 'usage', 'request_id': requestId, 'selection': ?selection?.toJson()}),
  );

  void approve(String request, {ApprovalScope scope = ApprovalScope.once}) => _respond(request, {
    'type': switch (scope) {
      ApprovalScope.once => 'approve',
      ApprovalScope.capsule => 'approve_capsule',
      ApprovalScope.chat => 'approve_chat',
      ApprovalScope.service => 'approve_service',
      ApprovalScope.tool => 'approve_tool',
    },
  });
  void deny(String request) => _respond(request, {'type': 'deny'});
  void choose(String request, int option) => _respond(request, {'type': 'choose', 'option': option});
  void answer(String request, List<QuestionAnswer> answers) => _respond(request, {
    'type': 'answers',
    'answers': [for (final a in answers) a.toJson()],
  });
  void dismiss(String request) => _respond(request, {'type': 'dismiss'});
  void connected(String request) => _respond(request, {'type': 'connected'});
  void connectionFailed(String request) => _respond(request, {'type': 'connection_failed'});
  void submitForm(String request, Map<String, Object?> values) =>
      _respond(request, {'type': 'form', 'values': values});
  void linkDone(String request) => _respond(request, {'type': 'done'});

  void verify(String request, List<int> sealedCode) =>
      _respond(request, {'type': 'verification', 'sealed_code': sealedCode});

  /// Sends credential values. They go to the vault on the server and are
  /// never sent back; the caller should clear its fields after this.
  void submitCredential(String request, Map<String, String> fields) =>
      _respond(request, {'type': 'credential', 'fields': fields});

  void _respond(String request, Map<String, Object?> response) =>
      _channel?.sink.add(jsonEncode({'type': 'respond', 'request': request, 'response': response}));

  Future<void> close() async {
    await _events.close();
    await _channel?.sink.close();
  }
}
