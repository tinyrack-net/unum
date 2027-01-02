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
  static final capsuleLibrary = Query((a) => a.capsulePage());
  static final capsuleTools = Query((a) => a.toolCapsules());
  static final capsules = Query((a) => a.capsules());
  static final secrets = Query((a) => a.secrets());
  static final policy = Query((a) => a.policy());
  static final policyTools = Query((a) => a.policyTools());
  static final schedules = Query((a) => a.schedules());
  static final unreadSchedules = Query((a) => a.unreadSchedules());
  static final noteAccess = Query((a) => a.noteAccess());
  static final notes = Query((a) => a.searchNotes(null, '', 0));
  static final chatSettings = Query((a) => a.chatSettings());
  static final agents = Query((a) => a.agents());
  static final prompts = Query((a) => a.prompts());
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
  SessionQueries(this.api, {this.hasBaseline});
  final bool Function()? hasBaseline;
  final CoreApi api;
  final _clock = Stopwatch()..start();
  final _entries = <Query<Object?>, _Entry>{};
  final _keys = <(String, Object?), Query<Object?>>{};
  static const _retention = Duration(minutes: 15);
  final chatSettingsRevision = ValueNotifier(0);
  final agentRevision = ValueNotifier(0);
  final promptRevision = ValueNotifier(0);
  final providerRevision = ValueNotifier(0);
  bool _closed = false;

  Query<T> key<T>((String, Object?) id, Future<T> Function(CoreApi) load) {
    final existing = _keys.remove(id);
    if (_keys.length >= 64) _entries.remove(_keys.remove(_keys.keys.first));
    final query = existing as Query<T>? ?? Query(load);
    if (!_closed) _keys[id] = query;
    return query;
  }

  Query<GalleryPage> conversationFiles(String id, String selected, {required bool initial}) {
    // Reuse a fresh window only when it contains the selected attachment.
    if (initial) {
      for (final entry in _keys.entries.toList().reversed) {
        if (entry.key.$1 != 'gallery' || entry.key.$2 is! (String, String)) continue;
        final (chat, _) = entry.key.$2 as (String, String);
        if (chat != id) continue;
        final query = entry.value as Query<GalleryPage>;
        final page = peek(query);
        if (page != null &&
            page.items.any((item) => item.id == selected) &&
            !_entries[query]!.stale &&
            _clock.elapsed - _entries[query]!.updated < const Duration(minutes: 1)) {
          return query;
        }
      }
    }
    return key(('gallery', (id, selected)), (api) => api.conversationFiles(id, around: selected));
  }

  Query<List<String>> models(String id) => key(('providers', id), (a) => a.providerModels(id));

  // A different client version can expose a different catalog. Never show
  // the old list, even while discovery is pending or fails after a save.
  void refreshModels(String id) {
    if (_closed) return;
    final query = models(id);
    _entries.remove(query);
    fresh(query).ignore();
  }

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

  // Only navigation may reuse a recent result. Live updates, retries and
  // reconnects still use the normal network read, even within this window.
  Duration get settingsFreshness => hasBaseline?.call() == true ? const Duration(minutes: 1) : Duration.zero;

  void warmSettings() {
    if (_closed) return;
    fetch(Queries.providers, staleTime: settingsFreshness).ignore();
    fetch(Queries.chatSettings, staleTime: settingsFreshness).ignore();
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

  // Continuations bypass the cache. Only initial pages and stable detail
  // reads are shared; keyed selections use the bounded session key pool.
  Future<CapsulePage> readCapsules(String q, String? cursor) => api.capsulePage(q: q, cursor: cursor);
  Query<ScheduleIndex> scheduleSelection(String? id, String q, String? state) =>
      key(('schedules', (id, q, state)), (a) => a.schedules(id: id, q: q.isEmpty ? null : q, state: state));
  Future<ScheduleIndex> readJobs(String q, String? state, String cursor) =>
      api.schedules(q: q.isEmpty ? null : q, state: state, cursor: cursor);

  Query<CapsuleSummary?> capsule(String id) => key((
    'capsules',
    ('summary', id),
  ), (a) async => (await a.capsulePage(id: id)).items.where((p) => p.id == id).firstOrNull);

  // A permission check must never reuse a read started before revocation.
  Future<bool> checkCapsuleBrowserAccess(CapsuleSummary card) async {
    final current = await fresh(capsule(card.id)).timeout(const Duration(seconds: 10));
    return current != null && current.revision == card.revision && current.canRunBrowser;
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
          key == Queries.policyTools ||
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

  PromptBlocks? get currentPrompts =>
      _entries[Queries.prompts]?.stale == false ? peek(Queries.prompts) : null;

  Future<PromptBlocks> savePrompts(PromptBlocks value) async => _keepPrompts(await api.savePrompts(value));

  Future<PromptBlocks> resetPrompts() async => _keepPrompts(await api.resetPrompts());

  PromptBlocks _keepPrompts(PromptBlocks saved) {
    if (!_closed) {
      _entries[Queries.prompts] = _Entry()
        ..stale = false
        ..data = saved
        ..touched = _clock.elapsed;
      promptRevision.value++;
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
      final chat = resource.substring('gallery:'.length);
      invalidate(
        _keys.entries
            .where((e) => e.key.$1 == 'gallery' && (e.key.$2 as (String, String)).$1 == chat)
            .map((e) => e.value),
      );
      return;
    }
    invalidate(_keys.entries.where((e) => e.key.$1 == resource).map((e) => e.value));
    switch (resource) {
      case 'providers':
        invalidate([Queries.providers]);
        providerRevision.value++;
      case 'sessions':
        invalidate([Queries.sessions, Queries.devices, Queries.policyTools]);
      case 'devices':
        invalidate([Queries.policyTools]);
      case 'projects':
        invalidate([Queries.projects, Queries.conversations, Queries.notes]);
      case 'conversations':
        invalidate([Queries.conversations]);
      case 'envs':
        invalidate([Queries.envs, Queries.policyTools]);
      case 'skills':
        invalidate([Queries.skills, Queries.skillAccess, Queries.policyTools]);
      case 'mcp':
        invalidate([Queries.mcpServers, Queries.mcpAccess, Queries.policyTools]);
      case 'files':
        invalidate([Queries.fileTimeline]);
      case 'capsules':
        invalidate([Queries.capsules, Queries.capsuleLibrary, Queries.capsuleTools, Queries.policyTools]);
      case 'vault':
        invalidate([Queries.secrets]);
      case 'policy':
        invalidate([Queries.policy, Queries.policyTools]);
      case 'schedules':
        invalidate([Queries.schedules, Queries.unreadSchedules]);
      case 'settings':
      case 'features':
        invalidate([Queries.noteAccess, Queries.policyTools]);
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
      case 'prompts':
        invalidate([Queries.prompts]);
        promptRevision.value++;
    }
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    chatSettingsRevision.dispose();
    agentRevision.dispose();
    promptRevision.dispose();
    providerRevision.dispose();
    _entries.clear();
    _keys.clear();
  }
}
