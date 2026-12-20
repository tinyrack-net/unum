import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core_client.dart';

/// The key and decoder travel together. Only explicitly declared reads can
/// enter the in-memory cache; credentials and one-shot responses never do.
class Query<T> {
  const Query(this.load);
  final Future<T> Function(CoreApi api) load;
}

abstract final class Queries {
  static final providers = Query((a) => a.providers());
  static final sessions = Query((a) => a.sessions());
  static final projects = Query((a) => a.projects());
  static final conversations = Query((a) => a.conversations());
  static final envs = Query((a) => a.envs());
  static final skills = Query((a) => a.skills());
  static final skillAccess = Query((a) => a.skillAccess());
  static final mcpServers = Query((a) => a.mcpServers());
  static final mcpAccess = Query((a) => a.mcpAccess());
  static final fileTimeline = Query((a) => a.fileTimeline());
  static final capsules = Query((a) => a.capsules());
  static final secrets = Query((a) => a.secrets());
  static final policy = Query((a) => a.policy());
  static final schedules = Query((a) => a.schedules());
  static final unreadSchedules = Query((a) => a.unreadSchedules());
  static final noteAccess = Query((a) => a.noteAccess());
  static final notes = Query((a) => a.searchNotes(null, '', 0));
  static final instructions = Query((a) => a.instructions());
  static final subagentSettings = Query((a) => a.subagentSettings());
}

/// A container is owned by exactly one authenticated session. Pages seed
/// their first frame synchronously, then await the shared revalidation.
/// No automatic retries: auth and explicit retry actions own error handling.
class SessionQueries {
  SessionQueries(this.api);
  final CoreApi api;
  final _scope = ProviderContainer(retry: (_, _) => null);
  late final _reads = FutureProvider.family<Object?, Query<Object?>>((ref, key) => key.load(api));
  final _invalid = <Query<Object?>>{};
  final _models = <String, Query<List<String>>>{};
  Query<List<String>> models(String id) => _models.putIfAbsent(id, () => Query((a) => a.providerModels(id)));
  final providerRevision = ValueNotifier(0);
  bool _closed = false;

  T? peek<T>(Query<T> key) {
    final provider = _reads(key);
    if (_closed || _invalid.contains(key) || !_scope.read(provider.exists)) return null;
    return _scope.read(provider).value as T?;
  }

  Future<T> fetch<T>(Query<T> key) async {
    if (_closed) throw StateError('Session ended');
    final provider = _reads(key);
    // Do not orphan a pending FutureProvider.future on a remote event.
    // A read after invalidation starts a new request; existing awaiters
    // follow the replacement instead of hanging until the next page visit.
    if (_invalid.remove(key) || (_scope.read(provider.exists) && !_scope.read(provider).isLoading)) {
      _scope.invalidate(provider);
    }
    return await _scope.read(provider.future) as T;
  }

  /// A versioned background read must not attach to a provider whose
  /// in-flight future can be invalidated by a concurrent local mutation.
  Future<T> fresh<T>(Query<T> key) {
    if (_closed) throw StateError('Session ended');
    invalidate([key]);
    return key.load(api);
  }

  void invalidate(Iterable<Query<Object?>> keys) {
    if (_closed) return;
    _invalid.addAll(keys);
  }

  Future<CustomInstructions> saveInstructions(CustomInstructions value) => api.instructions(value);

  void mutation(Uri uri) {
    final path = uri.pathSegments;
    final index = path.lastIndexOf('api');
    if (index < 0 || index + 1 >= path.length) return;
    final resource = path[index + 1] == 'settings' ? path.elementAtOrNull(index + 2) : path[index + 1];
    if (resource != null) changed(resource);
  }

  void changed(String resource) {
    switch (resource) {
      case 'providers':
        invalidate([Queries.providers]);
        _models.clear();
        providerRevision.value++;
      case 'sessions':
        invalidate([Queries.sessions]);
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
        invalidate([Queries.capsules]);
      case 'vault':
        invalidate([Queries.secrets]);
      case 'policy':
        invalidate([Queries.policy]);
      case 'schedules':
        invalidate([Queries.schedules, Queries.unreadSchedules]);
      case 'settings':
      case 'features':
        invalidate([Queries.noteAccess, Queries.subagentSettings]);
      case 'notes':
        invalidate([Queries.notes]);
      case 'instructions':
        invalidate([Queries.instructions]);
    }
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    providerRevision.dispose();
    _scope.dispose();
    _models.clear();
  }
}
