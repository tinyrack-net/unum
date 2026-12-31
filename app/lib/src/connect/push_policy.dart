import '../core_client.dart' show ConversationActivity;
import '../notifications/preferences.dart';
import 'push_event.dart';

/// Trusted session binding, not notification fields. Times are Unix seconds.
typedef ConnectPushSession = ({
  String serverId,
  String accountId,
  String sessionId,
  String deviceId,
  int expiresAt,
});
typedef ConnectPushSnapshot = ({ConnectPushSession session, List<ConversationActivity> activities});

enum ConnectPushKind { completed, failed, waiting }

/// Generic local message key only, regardless of showTitle.
final class ConnectPushAlert {
  ConnectPushAlert._(this.kind, this._open);
  final ConnectPushKind kind;
  Future<String?> Function()? _open;

  /// Click and resume share one action. Failure also consumes it.
  Future<String?> consume() async {
    final open = _open;
    _open = null;
    return await open?.call();
  }
}

/// Keep one instance per installation while running. Native ingress owns durable replay protection.
final class ConnectPushPolicy {
  ConnectPushPolicy({
    required this.preferences,
    required this.hasConsent,
    required this.currentSession,
    required this.localDeviceId,
    required this.isForeground,
    required this.nowSeconds,
    required this.refreshAuthenticated,
  });
  final AlertPreferences preferences;
  final bool Function() hasConsent;
  final ConnectPushSession? Function() currentSession;
  final String Function() localDeviceId;
  final bool Function() isForeground;
  final int Function() nowSeconds;

  /// Read fresh state over the authenticated connection. No push input is forwarded.
  final Future<ConnectPushSnapshot?> Function() refreshAuthenticated;
  final _seen = <String, int>{};

  bool _allowed(ConnectPushEvent e, ConnectPushSession session) {
    final now = nowSeconds();
    if (!hasConsent() ||
        !preferences.enabled ||
        currentSession() != session ||
        session.deviceId.trim().isEmpty ||
        session.deviceId != localDeviceId() ||
        session.serverId != e.serverId ||
        session.accountId != e.accountId ||
        session.sessionId != e.sessionId ||
        now >= session.expiresAt ||
        now < e.issuedAt ||
        now >= e.expiresAt) {
      return false;
    }
    return switch (e.event) {
      'completed' => preferences.completed && (e.elapsedMs ?? 0) >= preferences.minimumSeconds * 1000,
      'failed' => preferences.failed,
      'waiting' => preferences.waiting,
      _ => false,
    };
  }

  Future<String?> _verify(ConnectPushEvent e, ConnectPushSession session) async {
    if (!_allowed(e, session)) return null;
    final ConnectPushSnapshot? snapshot;
    try {
      snapshot = await refreshAuthenticated();
    } catch (_) {
      return null;
    }
    if (snapshot == null || snapshot.session != session || !_allowed(e, session)) return null;
    final activity = snapshot.activities.where((a) => a.id == e.conversationId).singleOrNull;
    if (activity == null || activity.revision != e.revision) return null;
    final matches = e.event == 'waiting'
        ? activity.state == 'waiting'
        : activity.state == 'idle' && activity.outcome == e.event && activity.unread;
    return matches ? activity.id : null;
  }

  /// A tap has already been displayed and claimed by native ingress. It
  /// arrives in the foreground, unlike a delivery. Never issue another alert.
  Future<String?> consumeTap(ConnectPushEvent event) async {
    final session = _claim(event);
    if (session == null) return null;
    return _verify(event, session);
  }

  /// Only accept verified ingress. Claim before awaiting to suppress concurrent
  /// deliveries and prevent a foreground event resurfacing after backgrounding.
  Future<ConnectPushAlert?> receive(ConnectPushEvent event) async {
    final session = _claim(event);
    if (session == null || isForeground() || await _verify(event, session) == null || isForeground()) {
      return null;
    }
    return ConnectPushAlert._(ConnectPushKind.values.byName(event.event), () => _verify(event, session));
  }

  ConnectPushSession? _claim(ConnectPushEvent event) {
    final now = nowSeconds();
    _seen.removeWhere((_, expiry) => expiry <= now);
    final session = currentSession();
    if (session == null || !_allowed(event, session) || _seen.containsKey(event.eventId)) return null;
    _seen[event.eventId] = event.expiresAt;
    return session;
  }
}
