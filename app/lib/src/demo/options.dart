import 'dart:async';

import 'package:flutter/foundation.dart';

enum DemoFlag { single, many, longNames, longChat, files, tools, offline, loading, error }

enum NextResult { normal, delayed, forbidden, serverError, offline, hold }

/// Only explicit user operations consume the override; background status and
/// unread-count polling must not win a race against the next tap.
class RequestGate extends ChangeNotifier {
  NextResult next = NextResult.normal;
  Completer<void>? _pending;
  bool get waiting => _pending != null;
  void arm(NextResult result) {
    next = result;
    notifyListeners();
  }

  void resume() {
    _pending?.complete();
    _pending = null;
    notifyListeners();
  }

  Future<int?> consume() async {
    final result = next;
    if (result == NextResult.normal) return null;
    next = NextResult.normal;
    if (result == NextResult.hold) _pending = Completer<void>();
    final wait = _pending?.future;
    notifyListeners();
    switch (result) {
      case NextResult.delayed:
        await Future<void>.delayed(const Duration(seconds: 2));
      case NextResult.hold:
        await wait;
      case NextResult.forbidden:
        return 403;
      case NextResult.serverError:
        return 503;
      case NextResult.offline:
        return 0;
      case NextResult.normal:
        break;
    }
    return null;
  }
}

const listPaths = {
  'settings.model': '/api/settings/providers',
  'env': '/api/envs',
  'settings.chat': '/api/settings/chat',
  'settings.instructions': '/api/agents',
  'settings.agents': '/api/agents',
  'settings.notes': '/api/notes/search',
  'settings.skills': '/api/skills',
  'settings.mcp': '/api/mcp',
  'settings.archive': '/api/conversations/archived',
  'settings.files': '/api/files',
  'settings.capsules': '/api/capsules/-/library',
  'settings.vault': '/api/vault/secrets',
  'settings.scheduled-tasks': '/api/schedules',
  'settings.account': '/api/sessions',
};

String? listPath(String id) => id == 'settings.notes'
    ? '/api/settings/features'
    : id.split('.').first == 'prompts'
    ? '/api/prompts'
    : listPaths[id.startsWith('env.') ? 'env' : id.replaceFirst(RegExp(r'\.(empty|browse)$'), '')];

Set<DemoFlag> availableFlags(String id) {
  if (id == 'chat.html') return {};
  if (id.split('.').first == 'prompts' ||
      const {'settings.instructions', 'settings.agents', 'settings.chat', 'settings.model'}.contains(id)) {
    return {DemoFlag.loading, DemoFlag.error};
  }
  if (id.startsWith('chat.') && id != 'chat.new') {
    return {
      if (id != 'chat.long') DemoFlag.longChat,
      if (id != 'chat.attachments') DemoFlag.files,
      if (id != 'chat.tools') DemoFlag.tools,
    };
  }
  if (listPath(id) == null || id.endsWith('.empty') || {'env.error', 'env.loading'}.contains(id)) return {};
  return {
    DemoFlag.single,
    DemoFlag.many,
    DemoFlag.longNames,
    if (id.startsWith('env.') && id != 'env.offline') DemoFlag.offline,
    if (!{'env.create', 'env.edit', 'env.delete'}.contains(id)) ...[DemoFlag.loading, DemoFlag.error],
  };
}
