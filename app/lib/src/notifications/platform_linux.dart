import 'dart:async';
import 'dart:convert';

import 'package:dbus/dbus.dart';

/// Freedesktop notifications are owned by the session daemon. Keep only
/// in-memory handles, not a persisted notification/payload database.
class LinuxAlerts {
  LinuxAlerts(this._response, {this._client});
  final void Function(int, bool) _response;
  static const _name = 'org.freedesktop.Notifications';
  final _tokens = <int, int>{};
  DBusClient? _client;
  StreamSubscription<DBusSignal>? _signals;
  Future<bool>? _ready;
  bool _markup = false;

  Future<bool> ready() => _ready ??= _connect();

  Future<bool> _connect() async {
    try {
      final client = _client ??= DBusClient.session();
      final server = _server = DBusRemoteObject(
        client,
        name: _name,
        path: DBusObjectPath('/org/freedesktop/Notifications'),
      );
      final result = await server.callMethod(
        _name,
        'GetCapabilities',
        [],
        replySignature: DBusSignature('as'),
      );
      _markup = result.returnValues.single.asStringArray().contains('body-markup');
      _signals = DBusSignalStream(
        client,
        sender: _name,
        path: server.path,
        interface: _name,
      ).listen(_handleSignal);
      return true;
    } catch (_) {
      await dispose();
      return false;
    }
  }

  void _handleSignal(DBusSignal signal) {
    if (signal.values.length != 2 || signal.values.first is! DBusUint32) return;
    final handle = signal.values.first.asUint32();
    final clicked = signal.name == 'ActionInvoked' && signal.values.last == DBusString('default');
    if (!clicked && signal.name != 'NotificationClosed') return;
    final token = _tokens.remove(handle);
    if (token != null) _response(token, clicked);
  }

  late DBusRemoteObject _server;

  Future<void> show(int token, String title, String body) async {
    final result = await _server.callMethod(_name, 'Notify', [
      DBusString('Unum'),
      DBusUint32(0),
      DBusString(''),
      DBusString(title),
      DBusString(_markup ? const HtmlEscape(HtmlEscapeMode.element).convert(body) : body),
      DBusArray.string(['default', 'Unum']),
      DBusDict.stringVariant({}),
      DBusInt32(-1),
    ], replySignature: DBusSignature('u'));
    _tokens[result.returnValues.single.asUint32()] = token;
  }

  Future<void> dismiss(int token) async {
    final handle = _tokens.entries.where((e) => e.value == token).firstOrNull?.key;
    if (handle == null) return;
    _tokens.remove(handle);
    await _server.callMethod(_name, 'CloseNotification', [DBusUint32(handle)]);
  }

  Future<void> dispose() async {
    _ready = null;
    await _signals?.cancel();
    await _client?.close();
    _client = null;
  }
}
