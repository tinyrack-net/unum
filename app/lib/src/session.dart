import 'l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'oidc_stub.dart' if (dart.library.js_interop) 'oidc_web.dart' as oidc;

import 'core_client.dart';
import 'chat/drafts.dart';
import 'activity.dart';
import 'files/external_stub.dart' if (dart.library.io) 'files/external_io.dart' show clearOpenCopies;
import 'queries.dart';
import 'recovery.dart';
import 'device/features.dart';
import 'device/local_server.dart';
import 'settings.dart';

/// Where the boot flow stands. The router redirects on it.
enum AppStage { loading, connect, unreachable, setup, login, ready }

/// One guard per nested settings editor, not one shared flag across routes.
enum SettingsDraft { skill, note, schedule, instructions, server }

class SettingsExits {
  final _guards = <SettingsDraft, Future<bool> Function()>{};
  void Function() register(SettingsDraft draft, Future<bool> Function() confirm) {
    _guards[draft] = confirm;
    // During route transitions the incoming page can register before the old
    // page disposes. An old completion must never clear the new page's guard.
    return () {
      if (_guards[draft] == confirm) _guards.remove(draft);
    };
  }

  FutureOr<bool> check(SettingsDraft draft) => _guards[draft]?.call() ?? true;
}

/// App-wide state: server, sign-in and the conversation list.
///
/// The router listens to it, so signing in or out moves to the right route
/// without pages calling each other.
class AppSession extends ChangeNotifier implements ChatObserver {
  late final recovery = Recovery(_retry);
  late final activity = ActivityStore()
    ..resources.reload = _syncResources
    ..resources.invalidate = (keys) {
      for (final key in keys) {
        _queries?.changed(key);
      }
      if (keys.contains('envs') && projects?.isNotEmpty == true) unawaited(_refreshEnvironmentNames());
    }
    ..syncList = refreshConversations
    ..titleFor = (id) => conversations?.where((c) => c.id == id).firstOrNull?.title;
  final settingsExits = SettingsExits();
  AppSession({SettingsStore? store, LocalServer? localServer})
    : _callback = oidc.takeCallback(),
      _store = store ?? SettingsStore() {
    device = DeviceFeatures.create(localServer: localServer, quit: () => DeviceFeatures.quitApp(device));
  }

  AppSession.demo() : _store = SettingsStore(), device = DeviceFeatures.inert(), _callback = null;
  bool get isDemo => config?.backend != null;
  VoidCallback? toggleDemo;
  String? initialRoute;

  final SettingsStore _store;
  bool developer = false;
  final mobilePreview = ValueNotifier(false);
  static const _developerKey = 'developer.server';

  Future<void> setDeveloper(bool enabled) async {
    final c = config!;
    await CoreApi(c).diagnostics(enabled);
    final prefs = await SharedPreferences.getInstance();
    if (config != c) return;
    if (enabled) {
      await prefs.setString(_developerKey, c.baseUrl);
    } else {
      await prefs.remove(_developerKey);
    }
    if (!enabled) mobilePreview.value = false;
    developer = enabled;
    notifyListeners();
  }

  Future<void> _forgetDeveloper() async {
    developer = false;
    mobilePreview.value = false;
    await (await SharedPreferences.getInstance()).remove(_developerKey);
  }

  /// This device's features and its connection to the server.
  late final DeviceFeatures device;

  AppStage stage = AppStage.loading;
  ChatDraftStore? _drafts;
  ChatDraftStore get drafts => _drafts ??= ChatDraftStore(api, login: isDemo ? null : config!.token);
  CoreConfig? _config;
  CoreConfig? get config => _config;
  set config(CoreConfig? value) {
    if (identical(value, _config)) return;
    if (_config?.token != null) {
      unawaited(clearOpenCopies());
      final logout = value != null && value.token == null;
      if (logout) {
        unawaited(drafts.close(clear: true));
      } else {
        unawaited(_drafts?.close());
      }
    }
    _drafts = null;
    _queries?.dispose();
    _queries = null;
    _environmentNames.clear();
    _api = null;
    activity.connect(null);
    _archiving.clear();
    _removed.clear();
    _checkingConversations = false;
    _running = null;
    _conversationRevision++;
    _refreshing = false;
    _config = value == null || value.token == null
        ? value
        : CoreConfig(
            baseUrl: value.baseUrl,
            token: value.token,
            local: value.local,
            backend: value.backend,
            chatObserver: this,
          );
  }

  SessionQueries? _queries;
  SessionQueries get queries => _queries ??= SessionQueries(api);

  @override
  void dispose() {
    unawaited(_drafts?.close());
    _attempt++;
    device.link.onOffline = null;
    _config = null;
    recovery.dispose();
    activity.dispose();
    mobilePreview.dispose();
    groupTools.dispose();
    _queries?.dispose();
    _queries = null;
    super.dispose();
  }

  ServerStatus? status;
  String? error;
  String? setupTicket;
  String? confirmation;
  bool signedOut = false;
  int _attempt = 0;
  final Map<String, String>? _callback;
  bool _handledCallback = false;

  List<ConversationSummary>? conversations;
  String? conversationError;
  List<Project>? projects;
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
    } on ApiException {
      // A missing label should never block the chat list. Show the stable ID.
    }
  }

  Project? project(String? id) => id == null ? null : projects?.where((p) => p.id == id).firstOrNull;

  void checkConnection() {
    if (stage == AppStage.ready && config?.token != null) recovery.start();
  }

  CoreApi? _api;
  CoreApi get api {
    final current = config!;
    return _api ??= CoreApi(
      current,
      onFailure: (e) {
        if (identical(config, current)) checkConnection();
      },
      onMutation: (uri) {
        if (identical(config, current)) _queries?.mutation(uri);
      },
    );
  }

  final groupTools = ValueNotifier(true);
  static const _groupKey = 'chat.groupTools';
  Future<void> setGroupTools(bool value) async {
    groupTools.value = value;
    if (!isDemo) await (await SharedPreferences.getInstance()).setBool(_groupKey, value);
  }

  /// Picks the server (stored, the page origin on the web, or ask) and
  /// checks what it needs.
  Future<void> boot() async {
    groupTools.value = (await SharedPreferences.getInstance()).getBool(_groupKey) ?? true;
    final stored = await _store.load();
    await device.init();
    final origin = webOrigin();
    final c = stored ?? (origin != null ? CoreConfig(baseUrl: origin) : null);
    if (c == null) {
      _set(AppStage.connect);
      return;
    }
    if (c.local) {
      config = c;
      return startLocal();
    }
    await open(c);
  }

  Future<void> startLocal() async {
    _set(AppStage.loading);
    final server = device.server;
    try {
      if (server == null || !server.bundled) throw StateError('Server not installed');
      server.onUnexpectedExit = _serverStopped;
      if (!server.running) await server.start();
      final saved = await _store.load();
      final c = CoreConfig(
        baseUrl: server.url,
        local: true,
        token: saved?.local == true && saved?.baseUrl == server.url && server.setupCode == null
            ? saved?.token
            : null,
      );
      await _store.save(c);
      await open(c);
    } catch (_) {
      await server?.stop();
      _serverStopped();
    }
  }

  void _serverStopped() {
    device.computer?.signedOut();
    _attempt++;
    if (config?.local == true) {
      recovery.reset();
      error = currentMessages.desktopFailure;
      _set(AppStage.unreachable);
      recovery.start(immediate: true);
      return;
    }
    config = null;
    error = currentMessages.desktopFailure;
    _set(AppStage.connect);
  }

  Future<void> configureServer(bool share, String browser) async {
    final c = config!;
    if (!c.local) throw StateError('Not a local server');
    final server = device.server!;
    _set(AppStage.loading);
    await device.computer?.signedOut();
    try {
      await server.configure(share, browser);
    } catch (_) {
      if (!server.running) return _serverStopped();
      await open(c);
      error = currentMessages.desktopFailure;
      notifyListeners();
      return;
    }
    await open(c);
  }

  Future<void> open(CoreConfig c, {ServerStatus? verified}) async {
    if (c.local && device.server?.running != true) return _serverStopped();
    final retrying = stage == AppStage.unreachable && identical(config, c);
    if (!retrying) recovery.reset();
    final opening = ++_attempt;
    await device.computer?.signedOut();
    if (opening != _attempt) return;
    confirmation = null;
    setupTicket = null;
    if (developer && config?.baseUrl != c.baseUrl) await setDeveloper(false);
    if (opening != _attempt) return;
    if (config?.baseUrl != c.baseUrl) status = null;
    config = c;
    c = config!;
    conversations = null;
    projects = null;
    conversationError = null;
    error = null;
    if (!retrying && verified == null) _set(AppStage.loading);
    try {
      final s = verified ?? await api.status();
      if (opening != _attempt) return;
      status = s;
      if (_callback != null && !_handledCallback) {
        _handledCallback = true;
        return await signInOidc(proof: _callback);
      }
      if (!s.configured && !s.oidcOnly) return _set(AppStage.setup);
      if (c.token == null) return await _loggedOut();
      try {
        final q = queries;
        final folders = await q.fetch(Queries.projects);
        if (opening != _attempt) return;
        final rows = await q.fetch(Queries.conversations);
        if (opening != _attempt) return;
        projects = folders;
        if (folders.isNotEmpty) unawaited(_refreshEnvironmentNames());
        conversations = rows;
      } on ApiException catch (e) {
        if (opening != _attempt) return;
        if (e.expired) return await _endSession(c, expired: true);
        if (e.connectionFailure) rethrow;
        conversationError = e.message;
      }
      final prefs = await SharedPreferences.getInstance();
      if (opening != _attempt) return;
      if (prefs.getString(_developerKey) == c.baseUrl) {
        await setDeveloper(true);
      } else {
        await _forgetDeveloper();
      }
      if (opening != _attempt) return;
      await drafts.load();
      if (opening == _attempt) _enter(c);
    } on ApiException catch (e) {
      if (opening != _attempt) return;
      _unreachable(e);
    } on TypeError {
      if (opening == _attempt) _unreachable(ApiException(0, currentMessages.coreTheServerDidNotAnswerLikeAn));
    }
  }

  void _unreachable(ApiException failure) {
    error = failure.status == 0 ? currentMessages.authConnectionFailed : 'HTTP ${failure.status}';
    _set(AppStage.unreachable);
    recovery.start(immediate: true);
  }

  Future<bool> _retry() async {
    final c = config;
    if (c == null) return true;
    final attempt = _attempt;
    if (c.local && device.server?.running != true) {
      try {
        final server = device.server!;
        if (server.url != c.baseUrl || !server.bundled) return false;
        await server.start();
        if (attempt != _attempt) return false;
        if (server.setupCode != null) {
          await open(c.withToken(null));
          return stage != AppStage.unreachable;
        }
      } catch (_) {
        return false;
      }
    }
    if (stage == AppStage.unreachable) {
      await open(c);
      return stage != AppStage.unreachable;
    }
    // Use fresh, read-only requests outside the query cache. The single-flight guard ignores nested failures.
    // Never replay the failed operation or recreate the mounted chat.
    final probe = api;
    try {
      final server = await probe.status();
      if (attempt != _attempt || !identical(c, config)) return true;
      await probe.projects();
      if (attempt != _attempt || !identical(c, config)) return true;
      status = server;
      error = null;
      if (recovery.blocked || conversationError != null) unawaited(refreshConversations());
      return true;
    } on ApiException catch (e) {
      if (attempt != _attempt || !identical(c, config)) return true;
      if (e.expired) {
        await _endSession(c, expired: true);
        return true;
      }
      error = e.status == 0 ? currentMessages.authConnectionFailed : 'HTTP ${e.status}';
      return !e.connectionFailure;
    } on TypeError {
      return false;
    }
  }

  Future<void> _loggedOut() async {
    await _forgetDeveloper();
    if (status!.oidcOnly && !signedOut) return signInOidc();
    _set(AppStage.login);
  }

  Future<void> signInOidc({Map<String, String>? proof}) async {
    final attempt = ++_attempt;
    final client = api;
    final retry = error != null;
    signedOut = false;
    confirmation = null;
    error = null;
    _set(AppStage.loading);
    try {
      if (proof == null) {
        final random = Random.secure();
        final verifier = base64Url.encode(List.generate(32, (_) => random.nextInt(256)));
        final start = await client.oidc('start', {
          'challenge': sha256.convert(utf8.encode(verifier)).toString(),
          'native': !kIsWeb,
          'device_name': defaultDeviceName(),
          'select_account': retry,
        });
        if (attempt != _attempt) return;
        proof = {'transaction_id': start['transaction_id'] as String, 'verifier': verifier};
        final url = start['authorization_url'] as String;
        if (kIsWeb) {
          oidc.redirect(url, proof);
          return;
        }
        final uri = Uri.parse(url);
        if (!['http', 'https'].contains(uri.scheme) ||
            !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
          throw ApiException(0, currentMessages.authBrowserFailed);
        }
        if (attempt != _attempt) return;
        confirmation = start['confirmation'] as String;
        _set(AppStage.login);
      }
      if (!proof.containsKey('verifier')) throw ApiException(403, currentMessages.authExpired);
      var failures = 0;
      while (attempt == _attempt) {
        final Map<String, dynamic> result;
        try {
          final exchange = client.oidc('exchange', proof);
          result = kIsWeb ? await exchange : await exchange.timeout(const Duration(seconds: 10));
          failures = 0;
        } on ApiException catch (e) {
          // Switching to the browser can interrupt a native connection.
          if (kIsWeb || e.status != 0 || ++failures > 2) rethrow;
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        if (attempt != _attempt) return;
        switch (result['status']) {
          case 'pending':
            await Future<void>.delayed(const Duration(seconds: 1));
          case 'setup':
            setupTicket = result['setup_ticket'] as String;
            confirmation = null;
            return _set(AppStage.setup);
          case 'signed_in':
            return await signedIn(result['token'] as String);
          default:
            throw ApiException(0, currentMessages.authInvalidResponse);
        }
      }
    } catch (e) {
      if (attempt != _attempt) return;
      confirmation = null;
      error = e is ApiException ? e.message : currentMessages.authFailed;
      _set(AppStage.login);
    } finally {
      if (attempt != _attempt && proof != null && !kIsWeb) {
        try {
          await client.oidc('cancel', proof);
        } catch (_) {}
      }
    }
  }

  void cancelOidc() {
    _attempt++;
    confirmation = null;
    signedOut = true;
    _set(AppStage.login);
  }

  Future<void> connect(String url, bool Function() current) async {
    final address = CoreConfig.normalize(url);
    final saved = await _store.load();
    final c = saved != null && !saved.local && saved.baseUrl == address
        ? saved
        : CoreConfig(baseUrl: address);
    final verified = await CoreApi(c).status().timeout(const Duration(seconds: 12));
    if (!current()) return;
    await device.server?.stop();
    await _store.save(c);
    await open(c, verified: verified);
  }

  Future<void> signedIn(String token) async {
    confirmation = null;
    signedOut = false;
    if (config!.local) device.server?.setupCode = null;
    setupTicket = null;
    final next = config!.withToken(token);
    await _store.save(next);
    config = next;
    final c = config!;
    projects = null;
    conversationError = null;
    conversations = null;
    await drafts.load();
    if (!identical(config, c)) return;
    _enter(c);
    await refreshConversations();
  }

  void _enter(CoreConfig c) {
    device.link.onOffline = () {
      if (identical(config, c)) checkConnection();
    };
    device.computer?.signedIn(c);
    _set(AppStage.ready);
  }

  Future<void> signOut() async {
    final c = config;
    if (c == null || c.token == null) return;
    if (!c.local || device.server?.running == true) unawaited(_revoke(c));
    await _endSession(c, expired: false);
  }

  Future<void> _revoke(CoreConfig c) async {
    try {
      await CoreApi(c).logout().timeout(const Duration(seconds: 4));
    } catch (_) {
      // The local sign-out must not depend on remote revocation.
    }
  }

  // A proxy can also return 401. Recheck the current session, never clear
  // credentials based on a page's possibly stale request.
  Future<void> unauthorized() async => checkConnection();

  Future<void> _endSession(CoreConfig c, {required bool expired}) async {
    if (!identical(config, c)) return;
    final ending = ++_attempt;
    signedOut = !expired;
    _set(AppStage.loading);
    recovery.reset();
    device.link.onOffline = null;
    final next = c.withToken(null);
    config = next;
    conversations = null;
    projects = null;
    conversationError = null;
    confirmation = setupTicket = null;
    _handledCallback = true;
    error = expired ? currentMessages.errorExpired : null;
    await Future.wait([
      _store.save(next),
      _forgetDeveloper(),
      if (device.computer != null) device.computer!.signedOut(),
    ]);
    if (ending != _attempt) return;
    if (status != null && (!c.local || device.server?.running == true)) {
      _set(AppStage.login);
    } else {
      error = null;
      _set(AppStage.unreachable);
      recovery.start(immediate: true);
    }
  }

  Future<void> changeServer() async {
    recovery.reset();
    if (developer && stage == AppStage.ready) await setDeveloper(false);
    await _forgetDeveloper();
    _attempt++;
    signedOut = false;
    await device.computer?.signedOut();
    await device.server?.stop();
    await _store.clear();
    config = null;
    conversations = null;
    _set(AppStage.connect);
  }

  bool get canChangeServer => webOrigin() == null;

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
      ((stage == AppStage.ready || device.server?.running == true || device.computer?.enabled == true) &&
          !activity.hasSnapshot) ||
      activity.all.any((a) => a.state == 'running' || a.state == 'waiting');

  String? _running;
  int _conversationRevision = 0;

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
    if (config?.token == null) return;
    _checkingConversations = true;
    queries.invalidate([Queries.projects, Queries.conversations]);
    unawaited(refreshConversations());
  }

  // Never join a request that may predate the watermark. A local mutation
  // or a manual refresh supersedes the read; ResourceSync will retry it.
  int _localChanges = 0;
  bool _refreshing = false;
  Future<bool> _syncResources(bool foldersChanged, bool chatsChanged, bool Function() current) async {
    if (_refreshing || config?.token == null) return false;
    final q = queries;
    final before = _localChanges;
    final revision = _conversationRevision;
    bool valid() =>
        current() && identical(_queries, q) && before == _localChanges && revision == _conversationRevision;
    try {
      final folders = foldersChanged ? await q.fresh(Queries.projects) : null;
      if (!valid()) return false;
      final rows = chatsChanged ? await q.fresh(Queries.conversations) : null;
      if (!valid()) return false;
      if (folders != null) {
        projects = folders;
        if (folders.isNotEmpty) unawaited(_refreshEnvironmentNames());
      }
      if (rows != null) {
        _replaceConversations(rows);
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

  void _replaceConversations(List<ConversationSummary> rows) {
    _removed.addAll((conversations ?? const <ConversationSummary>[]).map((c) => c.id));
    _removed.removeAll(rows.map((c) => c.id));
    conversations = rows;
  }

  Future<void> refreshConversations() async {
    final current = config;
    if (current?.token == null) return;
    final revision = ++_conversationRevision;
    _refreshing = true;
    conversationError = null;
    notifyListeners();
    try {
      final q = queries;
      final folders = await q.fresh(Queries.projects);
      if (!identical(current, config) || revision != _conversationRevision) return;
      final rows = await q.fresh(Queries.conversations);
      if (!identical(current, config) || revision != _conversationRevision) return;
      projects = folders;
      if (folders.isNotEmpty) unawaited(_refreshEnvironmentNames());
      _checkingConversations = false;
      _replaceConversations(rows);
      notifyListeners();
    } on ApiException catch (e) {
      if (!identical(current, config) || revision != _conversationRevision) return;
      _checkingConversations = false;
      if (e.unauthorized) {
        await unauthorized();
      } else {
        conversationError = e.message;
        notifyListeners();
      }
    } finally {
      if (revision == _conversationRevision) _refreshing = false;
    }
  }

  /// Adds a conversation created by the chat socket without a round trip.
  void addConversation(ConversationSummary c) {
    _localChanges++;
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
        _removed.add(c.id);
        store.delete(c.id, null);
      }
    }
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
      _removed.add(id);
      conversations = conversations?.where((c) => c.id != id).toList();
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
    if (identical(current, config)) await refreshConversations();
  }

  Future<void> deleteConversation(String id) async {
    final store = drafts;
    await api.deleteConversation(id);
    if (!identical(store, _drafts)) return;
    _localChanges++;
    _removed.add(id);
    store.delete(id, null);
    conversations = conversations?.where((c) => c.id != id).toList();
    notifyListeners();
  }

  /// Bumped when MCP servers change outside Settings (e.g. connected from a
  /// chat card), so an open Settings page reloads.
  int mcpVersion = 0;

  void notifyMcpChanged() {
    queries.invalidate([Queries.mcpServers]);
    mcpVersion++;
    notifyListeners();
  }

  void _set(AppStage s) {
    stage = s;
    // The device connection follows the signed-in session.
    activity.connect(!isDemo && s == AppStage.ready ? api : null);
    device.link.connectTo(!isDemo && s == AppStage.ready ? config : null);
    notifyListeners();
  }
}
