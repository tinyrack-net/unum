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
import 'connect/mobile_push.dart';
import 'local_scope.dart';
import 'chat/drafts.dart';
import 'activity.dart';
import 'files/thumbnail.dart' show evictAttachmentThumbnails;
import 'files/external_stub.dart' if (dart.library.io) 'files/external_io.dart' show clearOpenCopies;
import 'queries.dart';
import 'recovery.dart';
import 'device/features.dart';
import 'device/local_server.dart';
import 'settings.dart';

/// Where the boot flow stands. The router redirects on it.

enum AppStage { loading, connect, unreachable, setup, login, ready }

/// One guard per nested settings editor, not one shared flag across routes.
enum SettingsDraft {
  connectOrigin,
  browserProfile,
  skill,
  note,
  schedule,
  instructions,
  prompt,
  server,
  mcp,
  permissions,
  vault,
  provider,
  environment,
  parentEnvironment,
  account,
}

class SettingsExits {
  final _guards = <SettingsDraft, List<Future<bool> Function()>>{};

  /// A page pushed above the route's own editor registers under the same draft
  /// and answers for both until it closes: only the visible page can prompt.
  void Function() register(SettingsDraft draft, Future<bool> Function() confirm) {
    (_guards[draft] ??= []).add(confirm);
    // During route transitions the incoming page can register before the old
    // page disposes. An old completion must never clear the new page's guard.
    return () => _guards[draft]?.remove(confirm);
  }

  FutureOr<bool> check(SettingsDraft draft) => _guards[draft]?.lastOrNull?.call() ?? true;
}

/// App-wide state: server, sign-in and the conversation list.
///
/// The router listens to it, so signing in or out moves to the right route
/// without pages calling each other.
class AppSession extends ChangeNotifier implements ChatObserver {
  late final recovery = Recovery(_retry);
  late final activity = ActivityStore()
    ..resources.reload = _syncResources
    // HTTP reads started before this snapshot cannot be tied to its version.
    ..resources.onBaseline = () {
      _queries?.invalidate([Queries.providers, Queries.chatSettings]);
    }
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
    device.flushDrafts = () => _drafts?.flush();
  }

  AppSession.demo({SettingsStore? store})
    : _store = store ?? SettingsStore(),
      device = DeviceFeatures.inert(),
      _callback = null;
  bool get isDemo => config?.backend != null;
  VoidCallback? toggleDemo;
  String? initialRoute;

  final SettingsStore _store;
  bool developer = false;
  final mobilePreview = ValueNotifier(false);
  String? _accountId;
  String? get accountId => _accountId;
  bool get isConnect => config?.connectClient != null;
  bool get hasSession => config?.token != null || isConnect;
  String? _connectScope;
  String get preferenceScope => _connectScope ?? localScope(config!, accountId: _accountId);
  String get _developerKey => 'developer.$preferenceScope';

  static const _initLimit = Duration(seconds: 10);

  Future<void> _identify(CoreConfig login) async {
    try {
      final me = await api.me().timeout(_initLimit);
      if (identical(config, login)) _accountId = me.id;
    } on ApiException catch (e) {
      // Only a missing endpoint warrants legacy authentication. Never infer
      // a valid login from a public status response or a proxy error.
      if (e.status != 404) rethrow;
      if (identical(config, login)) await api.projects();
    }
  }

  bool _disablingDeveloper = false;
  bool get developerActive => !isConnect && developer && !_disablingDeveloper;
  Future<void>? _restoringDiagnostics;

  /// A server restart clears its in-memory diagnostics grant, not the login.
  /// Renew it right before opening a tool that needs it. Returns false when
  /// developer options were turned off meanwhile.
  Future<bool> renewDiagnostics() async {
    final current = config;
    bool active() => developerActive && identical(current, config);
    if (!active()) return false;
    final restore = _restoringDiagnostics ??= api.diagnostics(true);
    try {
      await restore;
    } finally {
      if (identical(restore, _restoringDiagnostics)) _restoringDiagnostics = null;
    }
    return active();
  }

  Future<AgentPreview> agentPreview(String id) async {
    final current = config;
    bool active() => developerActive && identical(config, current);
    if (current == null || !await renewDiagnostics() || !active()) {
      throw StateError('Developer options are disabled');
    }
    final preview = await api.agentPreview(id);
    if (!active()) throw StateError('Developer options are disabled');
    return preview;
  }

  Future<void> setDeveloper(bool enabled) async {
    if (isConnect) throw StateError('Diagnostics unavailable over Connect');
    _disablingDeveloper = !enabled;
    try {
      await _updateDeveloper(enabled);
    } finally {
      _disablingDeveloper = false;
    }
  }

  Future<void> _updateDeveloper(bool enabled) async {
    final c = config!;
    if (!enabled) {
      // A pending restore must never land after an explicit disable.
      await _restoringDiagnostics?.catchError((Object _) {});
      if (config != c) return;
    }
    await CoreApi(c).diagnostics(enabled);
    final prefs = await SharedPreferences.getInstance();
    if (config != c) return;
    if (enabled) {
      await prefs.setString(_developerKey, c.baseUrl);
    } else {
      await prefs.remove(_developerKey);
    }
    if (config != c) return;
    if (!enabled) mobilePreview.value = false;
    developer = enabled;
    notifyListeners();
  }

  Future<void> _forgetDeveloper() async {
    developer = false;
    mobilePreview.value = false;
    if (config?.token == null) return;
    final key = _developerKey;
    await (await SharedPreferences.getInstance()).remove(key);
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
    if (value != null) _requireDirect(value);
    cancelConnect();
    _replaceConfig(value);
  }

  void _replaceConfig(CoreConfig? value) {
    final prior = _config;
    final sameDirectLogin =
        prior?.token != null &&
        prior!.token == value?.token &&
        prior.baseUrl == value?.baseUrl &&
        prior.local == value?.local;
    final cleanup = _detachPush(revoke: !sameDirectLogin);
    if (!sameDirectLogin && cleanup == null && mobileNotifications && prior?.token?.isNotEmpty == true) {
      unawaited(MobilePush.clearStored(prior!, account: accountId));
    }
    unawaited(cleanup);
    final previous = _config?.connectClient;
    if (previous != null) _stopConnectRoutes();
    _connectScope = null;
    if (hasSession) {
      unawaited(clearOpenCopies());
      final logout = previous == null && value != null && value.token == null;
      if (logout) {
        unawaited(drafts.close(clear: true));
      } else {
        unawaited(_drafts?.close());
      }
    }
    _drafts = null;
    _queries?.dispose();
    _queries = null;
    _restoringDiagnostics = null;
    _environmentNames.clear();
    _accountId = null;
    developer = false;
    if (_api case final api?) evictAttachmentThumbnails(api);
    _api = null;
    activity.connect(null);
    previous?.close();
    _archiving.clear();
    _removed.clear();
    _windows.clear();
    _folded.clear();
    _links.clear();
    _refreshing = null;
    _retriedSidebar = false;
    _refreshAgain = false;
    conversations = null;
    projects = null;
    conversationError = null;
    openSidebarChat = null;
    _loadingMore.clear();
    _projectPageToken = null;
    _projectCursor = null;
    _projectDepth = 1;
    _projectLinks.clear();
    _legacy = false;
    _checkingConversations = false;
    _running = null;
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
  SessionQueries get queries =>
      _queries ??= SessionQueries(api, hasBaseline: () => activity.resources.hasBaseline);

  @override
  void dispose() {
    _disposed = true;
    unawaited(_detachPush(revoke: false));
    _stopConnectRoutes();
    cancelConnect();
    unawaited(_drafts?.close());
    _attempt++;
    device.link.onOffline = null;
    if (_api case final api?) evictAttachmentThumbnails(api);
    _config?.connectClient?.close();
    _config = null;
    _accountId = _connectScope = null;
    _loadingMore.clear();
    _folded.clear();
    linkNotifications.dispose();
    recovery.dispose();
    activity.dispose();
    mobilePreview.dispose();
    groupTools.dispose();
    pageTurns.dispose();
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

  void checkConnection() {
    if (stage == AppStage.ready && hasSession) recovery.start();
  }

  CoreApi? _api;
  CoreApi get api {
    final current = config!;
    return _api ??= CoreApi(
      current,
      onFailure: (e) {
        if (identical(config, current)) checkConnection();
      },
      onSuccess: () {
        if (stage == AppStage.ready && identical(config, current)) recovery.received();
      },
      onMutation: (uri) {
        if (identical(config, current)) _queries?.mutation(uri);
      },
    );
  }

  final pageTurns = ValueNotifier(true);
  static const _pageTurnsKey = 'chat.pageTurns';
  Future<void> setPageTurns(bool value) async {
    pageTurns.value = value;
    if (!isDemo) await (await SharedPreferences.getInstance()).setBool(_pageTurnsKey, value);
  }

  bool capsuleListView = false;
  static const _capsuleListKey = 'capsules.listView';
  Future<void> setCapsuleListView(bool value) async {
    capsuleListView = value;
    if (!isDemo) await (await SharedPreferences.getInstance()).setBool(_capsuleListKey, value);
  }

  final groupTools = ValueNotifier(true);
  static const _groupKey = 'chat.groupTools';
  Future<void> setGroupTools(bool value) async {
    groupTools.value = value;
    if (!isDemo) await (await SharedPreferences.getInstance()).setBool(_groupKey, value);
  }

  Future<void>? _deviceInit;

  /// Picks the server (stored, the page origin on the web, or ask) and
  /// checks what it needs.
  Future<bool> Function()? restoreProtectedSession;
  Future<void> Function()? clearProtectedSession;

  Future<void> boot() async {
    final attempt = ++_attempt;
    try {
      final preferences = await SharedPreferences.getInstance().timeout(_initLimit);
      if (attempt != _attempt) return;
      pageTurns.value = preferences.getBool(_pageTurnsKey) ?? true;
      capsuleListView = preferences.getBool(_capsuleListKey) ?? false;
      groupTools.value = preferences.getBool(_groupKey) ?? true;
      final stored = await _store.load().timeout(_initLimit);
      if (attempt != _attempt) return;
      // A timeout does not cancel native initialization. Rejoin it on retry.
      await (_deviceInit ??= device.init().whenComplete(() => _deviceInit = null)).timeout(_initLimit);
      if (attempt != _attempt) return;
      error = null;
      final origin = webOrigin();
      final c = stored ?? (origin != null ? CoreConfig(baseUrl: origin) : null);
      if (c == null) {
        final restore = restoreProtectedSession;
        if (restore != null && !signedOut) {
          final restored = await restore();
          if (restored || _disposed || hasSession) return;
          if (stage != AppStage.loading && attempt != _attempt) return;
        }
        return _set(AppStage.connect);
      }
      if (c.local) {
        config = c;
        return await startLocal();
      }
      await open(c);
    } catch (_) {
      if (attempt == _attempt) _unreachable(ApiException(0, currentMessages.authConnectionFailed));
    }
  }

  Future<void> startLocal() async {
    final attempt = ++_attempt;
    _set(AppStage.loading);
    final server = device.server;
    try {
      if (server == null || !server.bundled) throw StateError('Server not installed');
      server.onUnexpectedExit = _serverStopped;
      if (!server.running) await server.start();
      if (attempt != _attempt) return;
      final saved = await _store.load().timeout(_initLimit);
      if (attempt != _attempt) return;
      final c = CoreConfig(
        baseUrl: server.url,
        local: true,
        token: saved?.local == true && saved?.baseUrl == server.url && server.setupCode == null
            ? saved?.token
            : null,
      );
      await _persist(c);
      if (attempt == _attempt) await open(c);
    } catch (_) {
      if (attempt != _attempt) return;
      await server?.stop();
      if (attempt == _attempt) _serverStopped();
    }
  }

  void _serverStopped() {
    device.computer?.signedOut();
    _attempt++;
    final server = device.server;
    error = server != null && server.backend == BrowserBackend.embedded && !server.browserBundled
        ? currentMessages.desktopBrowserMissing
        : currentMessages.desktopFailure;
    if (config?.local == true) {
      recovery.reset();
      _set(AppStage.unreachable);
      recovery.start(immediate: true);
      return;
    }
    config = null;
    _set(AppStage.connect);
  }

  Future<void> configureServer(bool share, BrowserBackend backend, String browser) async {
    final c = config!;
    if (!c.local) throw StateError('Not a local server');
    final server = device.server!;
    _set(AppStage.loading);
    await device.computer?.signedOut();
    try {
      await server.configure(share, backend, browser);
    } catch (_) {
      if (!server.running) return _serverStopped();
      await open(c);
      error = currentMessages.desktopFailure;
      notifyListeners();
      return;
    }
    await open(c);
  }

  /// One route owner per Connect login, retained across transport handoffs.
  VoidCallback? onConnectDispose;
  // Enabled by the iOS/Android entry point only. No additional transport,
  // saved login or route is created to deliver notifications.
  bool mobileNotifications = false;
  void _attachPush({BrokerBinding? binding}) {
    final account = accountId;
    if (!mobileNotifications || isDemo || config?.local == true || !hasSession) return;
    final existing = linkNotifications.value;
    if (existing != null && existing.accountId == account) {
      unawaited(existing.refresh());
      return;
    }
    unawaited(_detachPush(revoke: true));
    late final MobilePush owner;
    owner = MobilePush(
      preferences: activity.preferences,
      accountId: account,
      expected: binding,
      currentApi: () =>
          !_disposed &&
              identical(linkNotifications.value, owner) &&
              stage == AppStage.ready &&
              accountId == account &&
              hasSession
          ? api
          : null,
      open: (id) => activity.open?.call(id),
    );
    linkNotifications.value = owner;
    unawaited(owner.start());
  }

  Future<void>? _detachPush({required bool revoke}) {
    final owner = linkNotifications.value;
    if (owner == null) return null;
    final cleanup = revoke ? owner.logout() : null;
    linkNotifications.value = null;
    owner.dispose();
    return cleanup;
  }

  final linkNotifications = ValueNotifier<MobilePush?>(null);

  void _stopConnectRoutes() {
    final stop = onConnectDispose;
    onConnectDispose = null;
    if (stop == null) return;
    try {
      stop();
    } catch (_) {
      // A failed route cleanup must not prevent local sign-out.
    }
  }

  bool _disposed = false;
  CoreConfig? _pendingConnect;

  void cancelConnect() {
    final pending = _pendingConnect;
    _pendingConnect = null;
    pending?.connectClient?.close();
  }

  static void _requireDirect(CoreConfig c) {
    final host = Uri.tryParse(CoreConfig.normalize(c.baseUrl))?.host;
    if (c.connectClient != null || host?.replaceFirst(RegExp(r'\.$'), '') == CoreConfig.connectOrigin.host) {
      throw ArgumentError('Connect requires a protected session');
    }
  }

  /// Takes ownership of a fresh protected client. Never expose a candidate to
  /// listeners, local storage or device services before authenticated /me.
  Future<bool> openConnect(
    CoreConfig candidate, {
    bool Function()? current,
    String? expectedAccount,
    Future<bool> Function()? beforeCommit,
    BrokerBinding? pushBinding,
  }) async {
    final client = candidate.connectClient;
    if (client == null) throw ArgumentError('Expected CoreConfig.connect');
    if (identical(client, config?.connectClient) || identical(client, _pendingConnect?.connectClient)) {
      throw StateError('Client already in use');
    }
    if (_disposed || hasSession || config?.local == true) {
      client.close();
      return false;
    }
    cancelConnect();
    final attempt = ++_attempt;
    final login = _pendingConnect = CoreConfig.connect(client, chatObserver: this);
    bool valid() => attempt == _attempt && identical(login, _pendingConnect) && (current?.call() ?? true);
    try {
      if (!valid()) return false;
      final me = await CoreApi(login).me().timeout(_initLimit);
      if (!valid() ||
          me.status != AccountStatus.active ||
          me.id.trim().isEmpty ||
          (expectedAccount != null && me.id != expectedAccount)) {
        return false;
      }
      if (beforeCommit != null && (!await beforeCommit() || !valid())) return false;
      final random = Random.secure();
      final scope = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
      recovery.reset();
      _pendingConnect = null;
      _replaceConfig(login);
      // No durable server identity is available. Do not share picker state
      // across servers that happen to return the same account ID.
      _connectScope = scope;
      _accountId = me.id;
      status = null;
      confirmation = setupTicket = error = null;
      signedOut = false;
      mobilePreview.value = false;
      device.link.onOffline = null;
      _set(AppStage.ready);
      if (!identical(config, login)) return false;
      _attachPush(binding: pushBinding);
      unawaited(_connectStatus(login));
      unawaited(refreshConversations());
      return true;
    } catch (_) {
      if (identical(config, login)) await _endSession(login, expired: false);
      return false;
    } finally {
      if (identical(_pendingConnect, login)) cancelConnect();
    }
  }

  /// Verify a fresh transport without disturbing the mounted Connect session.
  Future<bool> replaceConnect(
    CoreConfig candidate, {
    required CoreConfig previous,
    required String expectedAccount,
    required bool Function() current,
  }) async {
    final client = candidate.connectClient;
    if (client == null) throw ArgumentError('Expected CoreConfig.connect');
    if (identical(client, config?.connectClient) || identical(client, _pendingConnect?.connectClient)) {
      throw StateError('Client already in use');
    }
    final attempt = _attempt;
    final next = CoreConfig.connect(client, chatObserver: this);
    bool valid() =>
        current() &&
        !_disposed &&
        attempt == _attempt &&
        stage == AppStage.ready &&
        previous.connectClient != null &&
        identical(config, previous) &&
        expectedAccount.trim().isNotEmpty &&
        accountId == expectedAccount;
    var verified = false;
    try {
      if (!valid()) return false;
      cancelConnect();
      _pendingConnect = next;
      final me = await CoreApi(next).me().timeout(_initLimit);
      if (me.status != AccountStatus.active ||
          me.id != expectedAccount ||
          !valid() ||
          !identical(_pendingConnect, next)) {
        return false;
      }
      verified = true;
    } catch (_) {
      return false;
    } finally {
      if (identical(_pendingConnect, next)) _pendingConnect = null;
      if (!verified) client.close();
    }

    // Invalidate old completions, not account-scoped drafts, navigation or
    // picker state. Only resume live reads; never replay the failed operation.
    _attempt++;
    _config = next;
    if (_api case final api?) evictAttachmentThumbnails(api);
    _api = null;
    _queries?.dispose();
    _queries = null;
    _refreshing = null;
    _refreshAgain = false;
    _retriedSidebar = false;
    _loadingMore.clear();
    _projectPageToken = null;
    _archiving.clear();
    error = conversationError = null;
    activity.connect(api);
    previous.connectClient!.close();
    recovery.reset();
    if (!identical(config, next)) return false;
    activity.networkChange.value++;
    if (!identical(config, next)) return false;
    unawaited(linkNotifications.value?.refresh());
    unawaited(_connectStatus(next));
    unawaited(refreshConversations());
    notifyListeners();
    return identical(config, next);
  }

  // Informational only. A metadata outage is neither a rejected login nor a
  // reason to abandon a newly verified route. Ignore a superseded transport.
  Future<void> _connectStatus(CoreConfig current) async {
    try {
      final info = await CoreApi(current).status();
      if (!_disposed && identical(config, current) && stage == AppStage.ready) {
        status = info;
        notifyListeners();
      }
    } on Exception {
      // Another verified connection will fetch fresh metadata.
    }
  }

  Future<void> open(CoreConfig c, {ServerStatus? verified}) async {
    _requireDirect(c);
    cancelConnect();
    if (c.local && device.server?.running != true) return _serverStopped();
    final retrying = stage == AppStage.unreachable && identical(config, c);
    if (!retrying) recovery.reset();
    final opening = ++_attempt;
    try {
      await device.computer?.signedOut().timeout(_initLimit);
      if (opening != _attempt) return;
      confirmation = null;
      setupTicket = null;
      if (developer && config?.baseUrl != c.baseUrl) await setDeveloper(false).timeout(_initLimit);
      if (opening != _attempt) return;
      if (config?.baseUrl != c.baseUrl) status = null;
      config = c;
      c = config!;
      error = null;
      if (!retrying && verified == null) _set(AppStage.loading);
      final s = verified ?? await api.status();
      if (opening != _attempt) return;
      status = s;
      if (_callback != null && !_handledCallback) {
        _handledCallback = true;
        return await signInOidc(proof: _callback);
      }
      if (!s.configured && !s.oidcSetup) return _set(AppStage.setup);
      if (c.token == null) return await _loggedOut();
      await _finishLogin(c, opening, restoreDeveloper: true);
    } catch (e) {
      if (opening == _attempt) await _openingFailed(c, e);
    }
  }

  Future<void> _openingFailed(CoreConfig c, Object failure) async {
    if (failure is ApiException && failure.expired && c.token != null && identical(config, c)) {
      return _endSession(c, expired: true);
    }
    _unreachable(failure is ApiException ? failure : ApiException(0, currentMessages.authConnectionFailed));
  }

  Future<void> _finishLogin(CoreConfig c, int attempt, {required bool restoreDeveloper}) async {
    bool current() => attempt == _attempt && identical(config, c);
    await _identify(c);
    if (!current()) return;
    if (restoreDeveloper) {
      final prefs = await SharedPreferences.getInstance().timeout(_initLimit);
      if (!current()) return;
      if (prefs.getString(_developerKey) == c.baseUrl) {
        // A developer grant is optional. Bound the request itself so late
        // completion cannot switch on diagnostics for a different login.
        try {
          await api.diagnostics(true).timeout(_initLimit);
          if (current()) developer = true;
        } catch (_) {
          // Keep the saved preference for the next login.
        }
      }
    }
    if (!current()) return;
    await drafts.load().timeout(_initLimit);
    if (!current()) return;
    _enter(c);
    if (current()) unawaited(refreshConversations());
  }

  void _unreachable(ApiException failure) {
    error = failure.status == 0 ? currentMessages.authConnectionFailed : 'HTTP ${failure.status}';
    _set(AppStage.unreachable);
    recovery.start(immediate: true);
  }

  Future<bool> _retry() async {
    final c = config;
    if (c == null) {
      await boot();
      return stage != AppStage.unreachable;
    }
    final attempt = _attempt;
    if (c.local && device.server?.running != true) {
      try {
        final server = device.server!;
        if (server.url != c.baseUrl || !server.bundled) return false;
        await server.start();
        if (attempt != _attempt || !identical(c, config)) return true;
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
      if (c.connectClient != null) {
        final me = await probe.me().timeout(_initLimit);
        if (attempt != _attempt || !identical(c, config)) return true;
        if (me.status != AccountStatus.active || me.id != accountId) {
          await _endSession(c, expired: true);
          return true;
        }
      } else {
        final server = await probe.status();
        if (attempt != _attempt || !identical(c, config)) return true;
        await probe.projectPage();
        if (attempt != _attempt || !identical(c, config)) return true;
        status = server;
        if (recovery.showNotice) unawaited(linkNotifications.value?.refresh());
      }
      error = null;
      // A failed sidebar retry must not recursively start a new probe, or
      // keep a recovered chat blocked while pages finish loading.
      if (recovery.showNotice || (conversationError != null && !_retriedSidebar)) {
        _retriedSidebar = true;
        unawaited(refreshConversations());
      }
      return true;
    } on ApiException catch (e) {
      if (attempt != _attempt || !identical(c, config)) return true;
      if (e.expired || (c.connectClient != null && e.unauthorized)) {
        await _endSession(c, expired: true);
        return true;
      }
      error = e.status == 0 ? currentMessages.authConnectionFailed : 'HTTP ${e.status}';
      return !e.connectionFailure;
    } catch (_) {
      return false;
    }
  }

  bool _retriedSidebar = false;

  Future<void> _loggedOut() async {
    final attempt = _attempt;
    await _forgetDeveloper();
    if (attempt != _attempt) return;
    if ((status!.oidcOnly || status!.oidcSetup) && !signedOut) return signInOidc();
    _set(AppStage.login);
  }

  Future<void> signInOidc({Map<String, String>? proof}) async {
    if (isConnect) return;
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
        final start = await client
            .oidc('start', {
              'challenge': sha256.convert(utf8.encode(verifier)).toString(),
              'native': !kIsWeb,
              'device_name': defaultDeviceName(),
              'select_account': retry,
            })
            .timeout(_initLimit);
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
          result = await exchange.timeout(_initLimit);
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
          await client.oidc('cancel', proof).timeout(_initLimit);
        } catch (_) {}
      }
    }
  }

  void cancelOidc() {
    if (isConnect) return;
    _attempt++;
    confirmation = null;
    signedOut = true;
    _set(AppStage.login);
  }

  Future<void> connect(String url, bool Function() current) async {
    final address = CoreConfig.normalize(url);
    _requireDirect(CoreConfig(baseUrl: address));
    cancelConnect();
    final attempt = ++_attempt;
    bool valid() => attempt == _attempt && current();
    final saved = await _store.load().timeout(_initLimit);
    if (!valid()) return;
    final c = saved != null && !saved.local && saved.baseUrl == address
        ? saved
        : CoreConfig(baseUrl: address);
    final verified = await CoreApi(c).status().timeout(const Duration(seconds: 12));
    if (!valid()) return;
    await device.server?.stop();
    if (!valid()) return;
    await _persist(c);
    if (valid()) await open(c, verified: verified);
  }

  // SharedPreferences updates several keys asynchronously. Keep writes in
  // order even if an earlier caller timed out or signed out mid-save.
  Future<void> _writes = Future.value();
  Future<void> _persist(CoreConfig? next) {
    if (next != null) _requireDirect(next);
    final write = _writes.then((_) => next == null ? _store.clear() : _store.save(next));
    _writes = write.catchError((Object _) {});
    return write.timeout(_initLimit);
  }

  Future<void> signedIn(String token) async {
    if (isConnect) return;
    final attempt = ++_attempt;
    recovery.reset();
    confirmation = null;
    signedOut = false;
    if (config!.local) device.server?.setupCode = null;
    setupTicket = null;
    if (status case final s? when !s.configured) status = ServerStatus.afterSetup(s);
    final next = config!.withToken(token);
    config = next;
    final c = config!;
    _set(AppStage.loading);
    try {
      await _persist(next);
      if (attempt != _attempt || !identical(config, c)) return;
      await _finishLogin(c, attempt, restoreDeveloper: false);
    } catch (e) {
      if (attempt == _attempt && identical(config, c)) await _openingFailed(c, e);
    }
  }

  void _enter(CoreConfig c) {
    device.link.onOffline = () {
      if (identical(config, c)) checkConnection();
    };
    device.computer?.signedIn(c, accountId: accountId);
    _set(AppStage.ready);
    if (identical(config, c)) _attachPush();
  }

  Future<void> signOut() async {
    cancelConnect();
    final c = config;
    if (c == null || !hasSession) return;
    if (isConnect) return _endSession(c, expired: false);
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
    if (c.connectClient != null) {
      final cleanup = _detachPush(revoke: true);
      if (cleanup != null) {
        _set(AppStage.loading);
        await cleanup;
        if (_disposed || ending != _attempt || !identical(config, c)) return;
      }
      final clear = clearProtectedSession;
      clearProtectedSession = null;
      recovery.reset();
      config = null;
      if (clear != null) {
        try {
          await clear();
        } catch (_) {
          if (ending == _attempt && !_disposed) {
            error = currentMessages.connectFailure;
            _set(AppStage.connect);
          }
          return;
        }
        if (ending != _attempt || _disposed) return;
      }
      status = null;
      error = expired ? currentMessages.errorExpired : null;
      _set(AppStage.connect);
      return;
    }
    _set(AppStage.loading);
    recovery.reset();
    device.link.onOffline = null;
    final forgetting = _forgetDeveloper();
    final next = c.withToken(null);
    config = next;
    confirmation = setupTicket = null;
    _handledCallback = true;
    error = expired ? currentMessages.errorExpired : null;
    try {
      await Future.wait([
        _persist(next),
        forgetting,
        if (device.computer != null) device.computer!.signedOut(),
      ]).timeout(_initLimit);
    } catch (_) {
      if (ending == _attempt) _unreachable(ApiException(0, currentMessages.authConnectionFailed));
      return;
    }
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
    if (isConnect || _pendingConnect != null) return signOut();
    final changing = ++_attempt;
    recovery.reset();
    try {
      if (developer && stage == AppStage.ready) await setDeveloper(false).timeout(_initLimit);
      if (changing != _attempt) return;
      await _forgetDeveloper();
      if (changing != _attempt) return;
      signedOut = false;
      // Drop the capture channel and stop recovery before stopping the child.
      // Otherwise its disconnect can race a reconnect during server switching.
      device.link.onOffline = null;
      _set(AppStage.loading);
      recovery.reset();
      await device.computer?.signedOut();
      if (changing != _attempt) return;
      await device.server?.stop();
      if (changing != _attempt) return;
      await _persist(null);
      if (changing != _attempt) return;
      config = null;
      _set(AppStage.connect);
    } catch (_) {
      if (changing == _attempt) _unreachable(ApiException(0, currentMessages.authConnectionFailed));
    }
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
  bool _legacy = false;
  bool hasMoreConversations(String? project) => _windows[project]?.cursor != null;
  bool loadingMoreConversations(String? project) => _loadingMore.containsKey(project);
  String? openSidebarChat;
  // Direct links sit after the ordered pages until their page is loaded.
  final _links = <String>{};

  Future<int> freshProjectCount(String id) async {
    if (_legacy || isDemo) return (await api.conversations()).where((c) => c.project == id).length;
    return api.projectConversationCount(id);
  }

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
    Future<_SidebarData> legacy() async =>
        (rows: await q.fresh(Queries.conversations), windows: const <String?, _Window>{}, link: null);
    if (_legacy) return legacy();
    final current = config;
    final ConversationPage global;
    try {
      global = await q.api.conversationPage();
    } on ApiException catch (e) {
      if (e.status != 404) rethrow;
      return legacy();
    }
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
    _legacy = data.windows.isEmpty;
    // Even identical cursors may represent a different server snapshot.
    _loadingMore.removeWhere((scope, _) => _legacy || data.windows.containsKey(scope));
    if (_legacy) _folded.clear();
    _windows
      ..clear()
      ..addAll(data.windows);
    _links.clear();
    // Absence proves removal only for complete lists or a checked direct link.
    for (final c in conversations ?? const <ConversationSummary>[]) {
      if (_legacy ||
          c.id == data.link ||
          (_windows.containsKey(c.project) && !hasMoreConversations(c.project))) {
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
    if (_legacy) {
      // Deep links can start during widget build. Defer the refresh notification.
      await Future<void>.value();
      if (!identical(config, current)) return false;
      await refreshConversations();
      if (conversationError case final message?) throw ApiException(0, message);
      return conversations?.any((c) => c.id == id) == true;
    }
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
    final signedIn = !isDemo && !isConnect && s == AppStage.ready ? config : null;
    device.link.connectTo(
      signedIn,
      accountId: accountId,
      host: signedIn?.local == true ? device.server : null,
    );
    notifyListeners();
  }
}

typedef _Window = ({String? cursor, int depth});
typedef _SidebarData = ({List<ConversationSummary> rows, Map<String?, _Window> windows, String? link});
