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
import 'settings.dart';

part 'session/authentication.dart';
part 'session/sidebar.dart';

/// Where the boot flow stands. The router redirects on it.

enum AppStage { loading, connect, unreachable, setup, login, ready }

/// One guard per nested settings editor, not one shared flag across routes.
enum SettingsDraft {
  connectOrigin,
  resources,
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
class AppSession extends ChangeNotifier with _Authentication, _Sidebar {
  late final recovery = Recovery(_retry);
  @override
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
  AppSession({SettingsStore? store}) : _store = store ?? SettingsStore() {
    _callback = oidc.takeCallback();
    device = DeviceFeatures.create(quit: () => DeviceFeatures.quitApp(device));
    device.flushDrafts = () => _drafts?.flush();
  }

  AppSession.demo({SettingsStore? store})
    : _store = store ?? SettingsStore(),
      device = DeviceFeatures.inert() {
    _callback = null;
  }
  bool get isDemo => config?.backend != null;
  VoidCallback? toggleDemo;
  String? initialRoute;

  @override
  final SettingsStore _store;
  bool developer = false;
  final mobilePreview = ValueNotifier(false);
  String? _connectScope;
  String get preferenceScope => _connectScope ?? localScope(config!, accountId: _accountId);
  String get _developerKey => 'developer.$preferenceScope';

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
  @override
  late final DeviceFeatures device;

  @override
  ChatDraftStore? _drafts;
  @override
  ChatDraftStore get drafts => _drafts ??= ChatDraftStore(api, login: isDemo ? null : config!.token);
  CoreConfig? _config;
  @override
  CoreConfig? get config => _config;
  set config(CoreConfig? value) {
    if (identical(value, _config)) return;
    if (value != null) _requireDirect(value);
    cancelConnect();
    _replaceConfig(value);
  }

  void _replaceConfig(CoreConfig? value, {bool preserveLogin = false}) {
    final prior = _config;
    final sameDirectLogin =
        prior?.token != null && prior!.token == value?.token && prior.baseUrl == value?.baseUrl;
    final revoke = !sameDirectLogin && !preserveLogin;
    final cleanup = _detachPush(revoke: revoke);
    if (revoke && cleanup == null && mobileNotifications && prior?.token?.isNotEmpty == true) {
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
    _accountId = null;
    developer = false;
    if (_api case final api?) evictAttachmentThumbnails(api);
    _api = null;
    activity.connect(null);
    previous?.close();
    _resetSidebar();
    _config = value == null || value.token == null
        ? value
        : CoreConfig(baseUrl: value.baseUrl, token: value.token, backend: value.backend, chatObserver: this);
  }

  @override
  SessionQueries? _queries;
  @override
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

  void checkConnection() {
    if (stage == AppStage.ready && hasSession) recovery.start();
  }

  CoreApi? _api;
  @override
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
      await open(c);
    } catch (_) {
      if (attempt == _attempt) _unreachable(ApiException(0, currentMessages.authConnectionFailed));
    }
  }

  /// One route owner per Connect login, retained across transport handoffs.
  VoidCallback? onConnectDispose;
  // Enabled by the iOS/Android entry point only. No additional transport,
  // saved login or route is created to deliver notifications.
  bool mobileNotifications = false;
  void _attachPush({BrokerBinding? binding}) {
    final account = accountId;
    if (!mobileNotifications || isDemo || !hasSession) return;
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
    if (_disposed || hasSession) {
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
      final server = await CoreApi(login).status().timeout(_initLimit);
      if (!valid()) return false;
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
      status = server;
      confirmation = setupTicket = error = null;
      signedOut = false;
      mobilePreview.value = false;
      device.link.onOffline = null;
      _set(AppStage.ready);
      if (!identical(config, login)) return false;
      _attachPush(binding: pushBinding);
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
    late final ServerStatus server;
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
      server = await CoreApi(next).status().timeout(_initLimit);
      if (!valid() || !identical(_pendingConnect, next)) return false;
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
    status = server;
    if (_api case final api?) evictAttachmentThumbnails(api);
    _api = null;
    _queries?.dispose();
    _queries = null;
    _detachSidebar();
    error = null;
    activity.connect(api);
    previous.connectClient!.close();
    recovery.reset();
    if (!identical(config, next)) return false;
    activity.networkChange.value++;
    if (!identical(config, next)) return false;
    unawaited(linkNotifications.value?.refresh());
    unawaited(refreshConversations());
    notifyListeners();
    return identical(config, next);
  }

  // signedOut detaches synchronously, but its processes can still be exiting.
  // A new direct login must join that drain, even after a caller times out.
  Future<void>? _stoppingSharing;
  Future<void> _stopSharing({bool detached = false}) {
    final computer = device.computer;
    if (computer == null) return Future.value();
    if (_stoppingSharing case final pending?) return pending;
    final stop = computer.signedOut();
    // A detached owner has already invalidated its epoch. A late error is
    // not a connection failure for a subsequent login joining the drain.
    final drain = detached ? stop.catchError((Object _) {}) : stop;
    return _stoppingSharing = drain.whenComplete(() => _stoppingSharing = null);
  }

  Future<void> open(CoreConfig c, {ServerStatus? verified}) async {
    _requireDirect(c);
    cancelConnect();
    final retrying = stage == AppStage.unreachable && identical(config, c);
    if (!retrying) recovery.reset();
    final opening = ++_attempt;
    try {
      await _stopSharing().timeout(_initLimit);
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
    if (failure.code == 'protocol_mismatch') {
      // Incompatibility is neither logout nor a transient outage. Release
      // every live owner without revoking the saved login or pairing.
      _attempt++;
      device.link.onOffline = null;
      stage = AppStage.connect;
      cancelConnect();
      clearProtectedSession = null;
      _replaceConfig(null, preserveLogin: true);
      recovery.reset(clearSockets: true);
      status = null;
      confirmation = setupTicket = null;
      _handledCallback = true;
      mobilePreview.value = false;
      error = failure.message;
      // No asynchronous stage change: a fresh QR may already be active
      // when process cleanup completes or fails.
      unawaited(_stopSharing(detached: true));
      _set(AppStage.connect);
      return;
    }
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
      }
      final server = await probe.status();
      if (attempt != _attempt || !identical(c, config)) return true;
      if (c.connectClient == null) {
        await probe.projectPage();
        if (attempt != _attempt || !identical(c, config)) return true;
        if (recovery.showNotice) unawaited(linkNotifications.value?.refresh());
      }
      status = server;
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
      if (e.code == 'protocol_mismatch') {
        _unreachable(e);
        return true;
      }
      error = e.status == 0 ? currentMessages.authConnectionFailed : 'HTTP ${e.status}';
      return !e.connectionFailure;
    } catch (_) {
      return false;
    }
  }

  Future<void> _loggedOut() async {
    final attempt = _attempt;
    await _forgetDeveloper();
    if (attempt != _attempt) return;
    if ((status!.oidcOnly || status!.oidcSetup) && !signedOut) return signInOidc();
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
    final c = saved != null && saved.baseUrl == address ? saved : CoreConfig(baseUrl: address);
    final verified = await CoreApi(c).status().timeout(const Duration(seconds: 12));
    if (!valid()) return;
    await _persist(c);
    if (valid()) await open(c, verified: verified);
  }

  @override
  Future<void> signedIn(String token) async {
    if (isConnect) return;
    final attempt = ++_attempt;
    recovery.reset();
    confirmation = null;
    signedOut = false;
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
    unawaited(_revoke(c));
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
  @override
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
      await Future.wait([_persist(next), forgetting, _stopSharing()]).timeout(_initLimit);
    } catch (_) {
      if (ending == _attempt) _unreachable(ApiException(0, currentMessages.authConnectionFailed));
      return;
    }
    if (ending != _attempt) return;
    if (status != null) {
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
      // Drop the capture channel and stop recovery before disconnecting envd.
      // Otherwise its disconnect can race a reconnect during server switching.
      device.link.onOffline = null;
      _set(AppStage.loading);
      recovery.reset();
      await _stopSharing();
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

  /// Bumped when MCP servers change outside Settings (e.g. connected from a
  /// chat card), so an open Settings page reloads.
  int mcpVersion = 0;

  void notifyMcpChanged() {
    queries.invalidate([Queries.mcpServers]);
    mcpVersion++;
    notifyListeners();
  }

  @override
  void _set(AppStage s) {
    stage = s;
    // The device connection follows the signed-in session.
    activity.connect(!isDemo && s == AppStage.ready ? api : null);
    final signedIn = !isDemo && !isConnect && s == AppStage.ready ? config : null;
    device.link.connectTo(signedIn, accountId: accountId);
    notifyListeners();
  }
}
