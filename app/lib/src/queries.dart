import 'package:flutter/foundation.dart';

import 'core_client.dart';

/// The key and decoder travel together. Only explicitly declared reads can
/// enter the in-memory cache; credentials and one-shot responses never do.
class Query<T> {
  const Query(this.load);
  final Future<T> Function(CoreApi api) load;
}

abstract final class Queries {
  static final providers = Query((a) => a.providers());
  static final devices = Query((a) => a.devices());
  static final sessions = Query((a) => a.sessions());
  static final projects = Query((a) => a.projects());
  static final conversations = Query((a) => a.conversations());
  static final envs = Query((a) => a.envs());
  static final skills = Query((a) => a.skills());
  static final skillAccess = Query((a) => a.skillAccess());
  static final mcpServers = Query((a) => a.mcpServers());
  static final mcpAccess = Query((a) => a.mcpAccess());
  static final fileTimeline = Query((a) => a.fileTimeline());
  static final capsuleLibrary = Query((a) => a.capsuleLibrary());
  static final capsules = Query((a) => a.capsules());
  static final secrets = Query((a) => a.secrets());
  static final policy = Query((a) => a.policy());
  static final schedules = Query((a) => a.schedules());
  static final unreadSchedules = Query((a) => a.unreadSchedules());
  static final noteAccess = Query((a) => a.noteAccess());
  static final notes = Query((a) => a.searchNotes(null, '', 0));
  static final chatSettings = Query((a) => a.chatSettings());
  static final agents = Query((a) => a.agents());
}

class _Entry {
  Object? data;
  Future<Object?>? pending;
  Duration updated = Duration.zero;
  Duration touched = Duration.zero;
  bool stale = true;
}

/// Per-login snapshots. Invalidating a read detaches its writer, not its
/// awaiters. Versioned feed reads always start after their watermark.
class SessionQueries {
  SessionQueries(this.api);
  final CoreApi api;
  final _clock = Stopwatch()..start();
  final _entries = <Query<Object?>, _Entry>{};
  final _keys = <(String, Object?), Query<Object?>>{};
  static const _retention = Duration(minutes: 15);
  final chatSettingsRevision = ValueNotifier(0);
  final agentRevision = ValueNotifier(0);
  final providerRevision = ValueNotifier(0);
  bool _closed = false;

  Query<T> key<T>((String, Object?) id, Future<T> Function(CoreApi) load) {
    final existing = _keys.remove(id);
    if (_keys.length >= 64) _entries.remove(_keys.remove(_keys.keys.first));
    final query = existing as Query<T>? ?? Query(load);
    if (!_closed) _keys[id] = query;
    return query;
  }

  Query<List<ChatAttachment>> conversationFiles(String id) =>
      key(('gallery', id), (api) => api.conversationFiles(id));

  Query<List<String>> models(String id) => key(('providers', id), (a) => a.providerModels(id));

  Query<ModelOptions> modelOptions(String id, String model) =>
      key(('providers', (id, model)), (a) => a.modelOptions(id, model));

  T? peek<T>(Query<T> key) {
    final entry = _entries[key];
    if (_closed || entry == null) return null;
    final now = _clock.elapsed;
    if (now - entry.touched > _retention) entry.data = null;
    entry.touched = now;
    return entry.data as T?;
  }

  Future<T> fetch<T>(Query<T> key, {Duration staleTime = Duration.zero}) {
    if (_closed) throw StateError('Session ended');
    final entry = _entries[key];
    if (entry != null) {
      if (entry.pending case final pending?) return pending as Future<T>;
      if (!entry.stale && _clock.elapsed - entry.updated < staleTime) {
        final data = peek(key);
        if (data != null) return Future.value(data);
      }
    }
    return fresh(key);
  }

  // A permission check must not reuse a library read started before revocation.
  Future<bool> checkPodBrowserAccess(PodSummary pod) async {
    final pods = await fresh(Queries.capsuleLibrary).timeout(const Duration(seconds: 10));
    return pods.any((p) => p.id == pod.id && p.revision == pod.revision && p.canRunBrowser);
  }

  Future<T> fresh<T>(Query<T> key) {
    if (_closed) throw StateError('Session ended');
    final now = _clock.elapsed;
    _entries.removeWhere((_, e) => e.pending == null && now - e.touched > _retention);
    final entry = _entries.putIfAbsent(key, _Entry.new);
    entry.touched = now;
    late final Future<T> request;
    request = Future<T>.sync(() => key.load(api))
        .then(
          (value) {
            if (identical(entry.pending, request)) {
              entry.data = value;
              entry.stale = false;
              entry.updated = entry.touched = _clock.elapsed;
            }
            return value;
          },
          onError: (Object error, StackTrace stack) {
            if (identical(entry.pending, request)) {
              entry.stale = true;
              if (error is ApiException && const {401, 403, 404, 410}.contains(error.status)) {
                entry.data = null;
              }
            }
            Error.throwWithStackTrace(error, stack);
          },
        )
        .whenComplete(() {
          if (identical(entry.pending, request)) entry.pending = null;
        });
    entry.pending = request;
    return request;
  }

  void invalidate(Iterable<Query<Object?>> keys) {
    for (final key in keys) {
      final entry = _entries[key];
      if (entry == null) continue;
      entry.pending = null;
      entry.stale = true;
      if (key == Queries.secrets ||
          key == Queries.policy ||
          key == Queries.sessions ||
          key == Queries.noteAccess ||
          key == Queries.skillAccess ||
          key == Queries.mcpAccess) {
        entry.data = null;
      }
    }
  }

  // Editors may show their previous snapshot while revalidating. Chat must
  // not select an invalidated profile or skip its revision-triggered fetch.
  AgentProfiles? get currentAgents => _entries[Queries.agents]?.stale == false ? peek(Queries.agents) : null;

  Future<AgentProfiles> saveAgents(AgentProfiles value) async {
    final saved = await api.saveAgents(value);
    if (!_closed) {
      _entries[Queries.agents] = _Entry()
        ..stale = false
        ..data = saved
        ..touched = _clock.elapsed;
      agentRevision.value++;
    }
    return saved;
  }

  void mutation(Uri uri) {
    final path = uri.pathSegments;
    final index = path.lastIndexOf('api');
    if (index < 0 || index + 1 >= path.length) return;
    final resource = path[index + 1] == 'settings' ? path.elementAtOrNull(index + 2) : path[index + 1];
    if (resource == 'files') changed('gallery');
    if (resource != null) changed(resource);
  }

  void changed(String resource) {
    if (_closed) return;
    if (resource.startsWith('gallery:')) {
      final key = _keys[('gallery', resource.substring('gallery:'.length))];
      if (key != null) invalidate([key]);
      return;
    }
    invalidate(_keys.entries.where((e) => e.key.$1 == resource).map((e) => e.value));
    switch (resource) {
      case 'providers':
        invalidate([Queries.providers]);
        providerRevision.value++;
      case 'sessions':
        invalidate([Queries.sessions, Queries.devices]);
      case 'projects':
        invalidate([Queries.projects, Queries.conversations, Queries.notes]);
      case 'conversations':
        invalidate([Queries.conversations]);
      case 'envs':
        invalidate([Queries.envs]);
      case 'skills':
        invalidate([Queries.skills, Queries.skillAccess]);
      case 'mcp':
        invalidate([Queries.mcpServers, Queries.mcpAccess]);
      case 'files':
        invalidate([Queries.fileTimeline]);
      case 'capsules':
        invalidate([Queries.capsules, Queries.capsuleLibrary]);
      case 'vault':
        invalidate([Queries.secrets]);
      case 'policy':
        invalidate([Queries.policy]);
      case 'schedules':
        invalidate([Queries.schedules, Queries.unreadSchedules]);
      case 'settings':
      case 'features':
        invalidate([Queries.noteAccess]);
      case 'chat':
      case 'chat_settings':
        invalidate([Queries.chatSettings]);
        chatSettingsRevision.value++;
      case 'notes':
        invalidate([Queries.notes]);
      case 'instructions':
      case 'agents':
        invalidate([Queries.agents]);
        agentRevision.value++;
    }
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    chatSettingsRevision.dispose();
    agentRevision.dispose();
    providerRevision.dispose();
    _entries.clear();
    _keys.clear();
  }
}
