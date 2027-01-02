part of '../session.dart';

/// Owns directory pagination, scoped chat windows and in-flight list mutations.
mixin _Sidebar on _Authentication implements ChatObserver {
  ActivityStore get activity;
  DeviceFeatures get device;
  SessionQueries get queries;
  SessionQueries? get _queries;
  ChatDraftStore get drafts;
  ChatDraftStore? get _drafts;
  Future<void> unauthorized();

  // Transport renewal keeps the mounted account's windows, but in-flight
  // requests belong to the old client and cannot commit to the new one.
  void _detachSidebar() {
    _refreshing = null;
    _refreshAgain = false;
    _retriedSidebar = false;
    _loadingMore.clear();
    _projectPageToken = null;
    _archiving.clear();
    conversationError = null;
  }

  void _resetSidebar() {
    _detachSidebar();
    _environmentNames.clear();
    _removed.clear();
    _windows.clear();
    _folded.clear();
    _links.clear();
    conversations = null;
    projects = null;
    openSidebarChat = null;
    _projectCursor = null;
    _projectDepth = 1;
    _projectLinks.clear();
    _checkingConversations = false;
    _running = null;
  }

  List<ConversationSummary>? conversations;
  String? conversationError;
  List<Project>? projects;
  String? _projectCursor;
  int _projectDepth = 1;
  Object? _projectPageToken;
  final _projectLinks = <String>{};
  bool get hasMoreProjects => _projectCursor != null;
  bool get loadingProjects => _projectPageToken != null;

  // Sidebar pagination is independent of the complete editor directory. A
  // refresh replays only the visible prefix and resolves linked items by ID.
  Future<({List<Project> items, String? cursor, int depth, Set<String> links})> _directory(
    SessionQueries q,
  ) async {
    final depth = _projectDepth;
    final items = <String, Project>{};
    var pages = 0;
    String? cursor;
    final seen = <String>{};
    do {
      final page = await q.api.projectPage(cursor: cursor);
      for (final p in page.items) {
        items[p.id] = p;
      }
      cursor = page.nextCursor;
      if (cursor != null && !seen.add(cursor)) throw const ApiException(500, 'Repeated project cursor');
      pages++;
    } while (cursor != null && pages < depth && identical(q, _queries));
    final links = <String>{};
    if (cursor != null && identical(q, _queries)) {
      for (final id in {..._projectLinks, ..._windows.keys.nonNulls, ..._loadingMore.keys.nonNulls}) {
        if (items.containsKey(id) || !identical(q, _queries)) continue;
        final p = await q.api.projectById(id);
        if (p != null) {
          items[id] = p;
          links.add(id);
        }
      }
    }
    return (items: items.values.toList(), cursor: cursor, depth: pages, links: links);
  }

  void _applyDirectory(({List<Project> items, String? cursor, int depth, Set<String> links}) page) {
    projects = page.items;
    _projectCursor = page.cursor;
    _projectDepth = page.depth;
    _projectLinks
      ..clear()
      ..addAll(page.links);
    _pruneFolders(page.items);
    if (page.items.isNotEmpty) unawaited(_refreshEnvironmentNames());
  }

  Future<void> loadMoreProjects() async {
    final cursor = _projectCursor;
    if (cursor == null || loadingProjects) return;
    final before = projects;
    final token = _projectPageToken = Object();
    notifyListeners();
    try {
      final page = await api.projectPage(cursor: cursor);
      if (_projectPageToken != token || before != projects) return;
      if (page.nextCursor == cursor) throw const ApiException(500, 'Repeated project cursor');
      final rows = {
        for (final p in before ?? const <Project>[])
          if (!_projectLinks.contains(p.id)) p.id: p,
      };
      for (final p in page.items) {
        rows[p.id] = p;
        _projectLinks.remove(p.id);
      }
      for (final p in before ?? const <Project>[]) {
        if (_projectLinks.contains(p.id)) rows[p.id] = p;
      }
      projects = rows.values.toList();
      _projectDepth++;
      _projectCursor = page.nextCursor;
    } finally {
      if (_projectPageToken == token) {
        _projectPageToken = null;
        if (config != null) notifyListeners();
      }
    }
  }

  Future<void> ensureProject(String? id) async {
    if (id == null || !hasMoreProjects || project(id) != null) return;
    final current = config;
    final p = await api.projectById(id);
    if (current != config || p == null || project(id) != null || !hasMoreProjects) return;
    _projectLinks.add(id);
    projects = [...?projects, p];
    notifyListeners();
  }

  final _environmentNames = <String, String>{};
  String environmentName(String id) => _environmentNames[id] ?? id;

  Future<List<EnvInfo>> fetchEnvironments() async {
    final q = queries;
    final envs = await q.fetch(Queries.envs);
    if (identical(q, _queries)) {
      _environmentNames
        ..clear()
        ..addEntries(envs.map((e) => MapEntry(e.name, e.displayName)));
      notifyListeners();
    }
    return envs;
  }

  Future<void> _refreshEnvironmentNames() async {
    try {
      await fetchEnvironments();
    } catch (_) {
      // A missing label should never block the chat list. Show the stable ID.
    }
  }

  Project? project(String? id) => id == null ? null : projects?.where((p) => p.id == id).firstOrNull;

  bool _retriedSidebar = false;
  final _archiving = <String>{};
  // Scheduled runs can be opened but are never in the sidebar. Only evict
  // chats that actually disappeared, not every route absent from the list.
  final _removed = <String>{};
  bool conversationRemoved(String id) => _removed.contains(id);
  bool _checkingConversations = false;
  bool get busyForUpdate =>
      stage == AppStage.loading ||
      _running != null ||
      _archiving.isNotEmpty ||
      ((stage == AppStage.ready || device.computer?.enabled == true) && !activity.hasSnapshot) ||
      activity.all.any((a) => a.state == 'running' || a.state == 'waiting');

  String? _running;

  bool archiveBusy(String id) =>
      _running == id || _archiving.contains(id) || const {'running', 'waiting'}.contains(activity[id]?.state);

  @override
  void runningChanged(String? id) {
    if (_running == id || config == null) return;
    _running = id;
    notifyListeners();
  }

  @override
  String? sendError(String id) {
    if (_removed.contains(id)) return currentMessages.errorConversation;
    if (_checkingConversations || _archiving.contains(id)) return currentMessages.commonTryAgain;
    return null;
  }

  @override
  void conversationsChanged() {
    if (!hasSession) return;
    _checkingConversations = true;
    queries.invalidate([Queries.projects, Queries.conversations]);
    unawaited(refreshConversations());
  }

  // Never join a request that may predate the watermark. A local mutation
  // or another sidebar refresh supersedes the read; ResourceSync will retry it.
  int _localChanges = 0;
  int _conversationRevision = 0;
  Future<bool> _syncResources(bool foldersChanged, bool chatsChanged, bool Function() current) async {
    if (_refreshing != null || !hasSession) return false;
    final q = queries;
    final before = _localChanges;
    final revision = _conversationRevision;
    final beforeRows = conversations;
    final beforeProjects = projects;
    final open = openSidebarChat;
    bool valid() =>
        current() &&
        identical(_queries, q) &&
        before == _localChanges &&
        revision == _conversationRevision &&
        beforeRows == conversations &&
        beforeProjects == projects &&
        open == openSidebarChat;
    try {
      final directory = foldersChanged ? await _directory(q) : null;
      final folders = directory?.items;
      if (!valid()) return false;
      final rows = chatsChanged ? await _readConversations(q, folders ?? projects ?? const []) : null;
      if (!valid()) return false;
      if (directory != null) {
        _applyDirectory(directory);
      }
      if (rows != null) {
        _applyConversations(rows);
        conversationError = null;
      }
      notifyListeners();
      return true;
    } on ApiException catch (e) {
      if (valid() && e.unauthorized) await unauthorized();
      return false;
    } catch (_) {
      if (valid()) rethrow;
      return false;
    }
  }

  // A null scope is the global list, not the union of projects.
  final _windows = <String?, _Window>{};
  final _loadingMore = <String?, Object>{};
  bool hasMoreConversations(String? project) => _windows[project]?.cursor != null;
  bool loadingMoreConversations(String? project) => _loadingMore.containsKey(project);
  String? openSidebarChat;
  // Direct links sit after the ordered pages until their page is loaded.
  final _links = <String>{};

  Future<int> freshProjectCount(String id) => api.projectConversationCount(id);

  // Folded scopes don't participate in feed refreshes. Bound both the number
  // of empty folders and the total retained depth (50 rows per page).
  final _folded = <String, ({_Window window, List<ConversationSummary> rows})>{};
  static const _pageBudget = 32;

  void _pruneFolders(List<Project> folders) {
    final ids = folders.map((p) => p.id).toSet();
    _folded.removeWhere((id, _) => !ids.contains(id));
    _loadingMore.removeWhere((id, _) => id != null && !ids.contains(id));
  }

  Future<void> expandProject(String id) async {
    if (!_windows.containsKey(null) || _windows.containsKey(id)) return;
    final cached = _folded.remove(id);
    if (cached == null) return _loadPage(id);
    _windows[id] = cached.window;
    // Prefer current direct links and socket creations over old summaries.
    final current = {for (final c in conversations!) c.id: c};
    final restored = <String, ConversationSummary>{
      for (final c in cached.rows)
        if (!_removed.contains(c.id)) c.id: current[c.id] ?? c,
    };
    _links.removeAll(restored.keys);
    conversations = [
      for (final c in current.values)
        if (!restored.containsKey(c.id) && !_links.contains(c.id)) c,
      ...restored.values,
      for (final c in current.values)
        if (_links.contains(c.id)) c,
    ];
    await _loadPage(id, replay: true);
  }

  void collapseProject(String id) {
    final pending = _loadingMore.remove(id);
    final window = _windows.remove(id);
    if (window == null) {
      // Invalidate any concurrent feed read that included this pending scope.
      if (pending != null) _conversationRevision++;
      return;
    }
    if (window.depth <= _pageBudget) {
      final rows = conversations!.where((c) => c.project == id && !_links.contains(c.id)).toList();
      _folded[id] = (window: window, rows: rows);
      int cost() =>
          _folded.values.fold(0, (n, entry) => n + max(entry.window.depth, (entry.rows.length + 49) ~/ 50));
      while (cost() > _pageBudget) {
        _folded.remove(_folded.keys.first);
      }
    }
    conversations = conversations!.where((c) {
      if (c.project != id) return true;
      final keep = c.id == openSidebarChat || activity[c.id] != null;
      if (keep) {
        _links.add(c.id);
      } else {
        _links.remove(c.id);
      }
      return keep;
    }).toList();
    notifyListeners();
  }

  Future<_SidebarData> _readConversations(SessionQueries q, List<Project> folders) async {
    final current = config;
    final global = await q.api.conversationPage();
    final windows = <String?, _Window>{};
    final rows = <String, ConversationSummary>{};
    if (global.main case final main?) rows[main.id] = main;
    // Include pending first pages so a watermark cannot skip an opening folder.
    // Replay loaded depth from fresh cursors,
    // with at most four requests in flight regardless of the number of folders.
    final scopes = <String?>[
      null,
      for (final p in folders)
        if (_windows.containsKey(p.id) || _loadingMore.containsKey(p.id)) p.id,
    ].iterator;
    Future<void> worker() async {
      while (identical(current, config) && scopes.moveNext()) {
        final scope = scopes.current;
        final depth = _windows[scope]?.depth ?? 1;
        windows[scope] = await _readWindow(
          q.api,
          scope,
          depth,
          rows,
          () => identical(current, config),
          first: scope == null ? global : null,
        );
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    // Unmapped activity has a header indicator. Only revalidate the open chat,
    // not every unread chat or row displaced by a change in ordering.
    final open = openSidebarChat;
    if (open != null &&
        !rows.containsKey(open) &&
        identical(current, config) &&
        conversations?.any((c) => c.id == open) == true) {
      final item = await q.api.conversationSummary(open);
      if (item != null) rows[open] = item;
      return (rows: rows.values.toList(), windows: windows, link: open);
    }
    return (rows: rows.values.toList(), windows: windows, link: null);
  }

  Future<_Window> _readWindow(
    CoreApi client,
    String? project,
    int depth,
    Map<String, ConversationSummary> rows,
    bool Function() current, {
    ConversationPage? first,
    String? cursor,
  }) async {
    var page = first ?? await client.conversationPage(project: project, cursor: cursor);
    for (var n = 1; ; n++) {
      for (final c in page.items) {
        rows[c.id] = c;
      }
      if (n >= depth || page.nextCursor == null || !current()) return (cursor: page.nextCursor, depth: n);
      page = await client.conversationPage(project: project, cursor: page.nextCursor);
    }
  }

  void _applyConversations(_SidebarData data) {
    // Even identical cursors may represent a different server snapshot.
    _loadingMore.removeWhere((scope, _) => data.windows.containsKey(scope));
    _windows
      ..clear()
      ..addAll(data.windows);
    _links.clear();
    // Absence proves removal only for complete lists or a checked direct link.
    for (final c in conversations ?? const <ConversationSummary>[]) {
      if (c.id == data.link || (_windows.containsKey(c.project) && !hasMoreConversations(c.project))) {
        _removed.add(c.id);
      }
    }
    _removed.removeAll(data.rows.map((c) => c.id));
    if (data.link case final id? when !_removed.contains(id)) _links.add(id);
    conversations = data.rows;
  }

  Future<void> loadMoreConversations(String? project) async {
    if (hasMoreConversations(project)) await _loadPage(project);
  }

  Future<void> _loadPage(String? project, {bool replay = false}) async {
    if (_loadingMore.containsKey(project)) return;
    final request = _loadingMore[project] = Object();
    final window = _windows[project];
    // A server page can prove an earlier removal was restored, but must not
    // undo a local deletion that completed while the request was in flight.
    final removedBefore = _removed.toSet();
    bool current() => _loadingMore[project] == request && _windows[project] == window;
    final changes = _localChanges;
    if (replay) {
      // Auto-expansion can run during widget build.
      await Future<void>.value();
      if (!current()) return;
    }
    if (window != null) notifyListeners();
    try {
      final items = <String, ConversationSummary>{};
      final loaded = await _readWindow(
        api,
        project,
        replay ? window!.depth : 1,
        items,
        current,
        cursor: replay ? null : window?.cursor,
      );
      if (!current()) return;
      if (replay) {
        if (changes != _localChanges) {
          unawaited(refreshConversations());
          return;
        }
        for (final c in conversations!) {
          if (c.project != project || items.containsKey(c.id)) continue;
          if (loaded.cursor == null) {
            _removed.add(c.id);
            _links.remove(c.id);
          } else if (c.id == openSidebarChat || activity[c.id] != null) {
            _links.add(c.id);
          }
        }
      }
      final rows = {
        for (final c in conversations!)
          if (!_links.contains(c.id) && (!replay || c.project != project)) c.id: c,
      };
      for (final c in items.values) {
        if (removedBefore.contains(c.id)) _removed.remove(c.id);
        if (_removed.contains(c.id)) continue;
        _links.remove(c.id);
        rows[c.id] = c;
      }
      conversations = [
        ...rows.values,
        for (final c in conversations!)
          if (_links.contains(c.id)) c,
      ];
      _windows[project] = replay ? loaded : (cursor: loaded.cursor, depth: (window?.depth ?? 0) + 1);
    } on ApiException catch (e) {
      if (_loadingMore[project] != request) return;
      if (e.unauthorized) {
        await unauthorized();
      } else if (!replay) {
        rethrow;
      }
    } finally {
      if (_loadingMore[project] == request) {
        _loadingMore.remove(project);
        notifyListeners();
      }
    }
  }

  /// Missing from a page is not evidence of archive. Scheduled runs can
  /// also return 404 here, so this lookup alone never marks an ID removed.
  Future<bool> ensureConversation(String id) async {
    if (conversations?.any((c) => c.id == id) == true) return true;
    final current = config;
    final wasRemoved = _removed.contains(id);
    final item = await api.conversationSummary(id);
    if (!identical(current, config) || item == null || (!wasRemoved && _removed.contains(id))) return false;
    if (conversations?.any((c) => c.id == id) != true) {
      _removed.remove(id);
      final stale = _links.where((key) => key != openSidebarChat && activity[key] == null).toSet();
      _links
        ..removeAll(stale)
        ..add(id);
      conversations = [...?conversations?.where((c) => !stale.contains(c.id)), item];
      notifyListeners();
    }
    return true;
  }

  void _removeConversation(String id) {
    _removed.add(id);
    _links.remove(id);
    final row = conversations?.where((c) => c.id == id).firstOrNull;
    if (row == null) return;
    if (_windows.containsKey(row.project)) _loadingMore.remove(row.project);
    conversations = conversations!.where((c) => c.id != id).toList();
  }

  Future<void>? _refreshing;
  bool _refreshAgain = false;

  // Activity bursts share one worker pool and at most one trailing refresh.
  Future<void> refreshConversations() {
    if (_refreshing != null) {
      _refreshAgain = true;
      return _refreshing!;
    }
    final current = config;
    return _refreshing = Future.microtask(() async {
      try {
        while (identical(current, config)) {
          _refreshAgain = false;
          await _refreshOnce();
          if (!_refreshAgain) break;
        }
      } finally {
        if (identical(current, config)) _refreshing = null;
      }
    });
  }

  Future<void> _refreshOnce() async {
    final current = config;
    if (!hasSession) return;
    _conversationRevision++;
    conversationError = null;
    notifyListeners();
    try {
      final q = queries;
      final beforeProjects = projects;
      final changes = _localChanges;
      final directory = await _directory(q);
      final folders = directory.items;
      if (!identical(current, config)) return;
      final before = conversations;
      final revision = _conversationRevision;
      final open = openSidebarChat;
      final rows = await _readConversations(q, folders);
      if (!identical(current, config)) return;
      // A socket creation, deep link or load-more completed during this read.
      // Never classify those newer rows as removed from an older response.
      if (changes != _localChanges ||
          revision != _conversationRevision ||
          before != conversations ||
          beforeProjects != projects ||
          open != openSidebarChat) {
        _refreshAgain = true;
        return;
      }
      _applyDirectory(directory);
      _checkingConversations = false;
      _retriedSidebar = false;
      _applyConversations(rows);
      notifyListeners();
    } catch (e) {
      if (!identical(current, config)) return;
      _checkingConversations = false;
      conversationError = e is ApiException ? e.message : currentMessages.coreTheServerDidNotAnswerLikeAn;
      notifyListeners();
      if (e is ApiException && e.unauthorized && identical(current, config)) await unauthorized();
    }
  }

  /// Adds a conversation created by the chat socket without a round trip.
  void addConversation(ConversationSummary c) {
    _localChanges++;
    _links.remove(c.id);
    _removed.remove(c.id);
    queries.invalidate([Queries.conversations]);
    conversations = [c, ...?conversations?.where((x) => x.id != c.id)];
    notifyListeners();
  }

  /// Moves a conversation to the top after a new message.
  void touchConversation(String id) {
    _localChanges++;
    queries.invalidate([
      Queries.conversations,
      Queries.capsules,
      Queries.fileTimeline,
      Queries.skills,
      Queries.notes,
      Queries.schedules,
      Queries.secrets,
    ]);
    final list = conversations;
    if (list == null) return;
    final i = list.indexWhere((c) => c.id == id);
    if (i <= 0) return;
    _links.remove(id);
    conversations = [list[i], ...list.where((c) => c.id != id)];
    notifyListeners();
  }

  Future<Project> createProject({
    required String name,
    required String env,
    required String path,
    bool createFolder = false,
  }) async {
    final current = config;
    final p = await api.createProject(name: name, env: env, path: path, createFolder: createFolder);
    if (!identical(current, config)) return p;
    _localChanges++;
    if (hasMoreProjects) _projectLinks.add(p.id);
    projects = [...?projects?.where((x) => x.id != p.id), p]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    notifyListeners();
    return p;
  }

  Future<void> renameProject(String id, String name) async {
    final current = config;
    final p = await api.renameProject(id, name);
    if (!identical(current, config)) return;
    _localChanges++;
    projects = [for (final x in projects ?? <Project>[]) x.id == id ? p : x];
    notifyListeners();
  }

  /// Deletes the project and its conversations (not the folder's files).
  Future<void> deleteProject(String id) async {
    final store = drafts;
    await api.deleteProject(id);
    if (!identical(store, _drafts)) return;
    _localChanges++;
    store.delete(null, id);
    for (final c in conversations ?? <ConversationSummary>[]) {
      if (c.project == id) {
        _links.remove(c.id);
        _removed.add(c.id);
        store.delete(c.id, null);
      }
    }
    _projectLinks.remove(id);
    _folded.remove(id);
    _windows.remove(id);
    _loadingMore.remove(id);
    projects = projects?.where((p) => p.id != id).toList();
    conversations = conversations?.where((c) => c.project != id).toList();
    notifyListeners();
  }

  Future<void> archiveConversation(String id) async {
    final current = config;
    if (!_archiving.add(id)) return;
    notifyListeners();
    try {
      await api.archiveConversation(id);
      if (!identical(current, config)) return;
      _localChanges++;
      _removeConversation(id);
    } finally {
      if (identical(current, config)) {
        _archiving.remove(id);
        notifyListeners();
      }
    }
  }

  Future<void> restoreConversation(String id) async {
    final current = config;
    await api.restoreConversation(id);
    if (!identical(current, config)) return;
    _removed.remove(id);
    await refreshConversations();
  }

  Future<void> deleteConversation(String id) async {
    final store = drafts;
    await api.deleteConversation(id);
    if (!identical(store, _drafts)) return;
    _localChanges++;
    _removeConversation(id);
    store.delete(id, null);
    notifyListeners();
  }
}

typedef _Window = ({String? cursor, int depth});
typedef _SidebarData = ({List<ConversationSummary> rows, Map<String?, _Window> windows, String? link});
