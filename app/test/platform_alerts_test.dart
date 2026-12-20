@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/notifications/platform.dart';
import 'package:unum_app/src/notifications/platform_linux.dart';

const _name = 'org.freedesktop.Notifications';

class _Daemon extends DBusObject {
  _Daemon() : super(DBusObjectPath('/org/freedesktop/Notifications'));
  final shown = <List<DBusValue>>[];
  final closed = <int>[];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _name) return DBusMethodErrorResponse.unknownInterface();
    switch (call.name) {
      case 'GetCapabilities':
        return DBusMethodSuccessResponse([
          DBusArray.string(['actions', 'body-markup']),
        ]);
      case 'Notify':
        shown.add(call.values);
        return DBusMethodSuccessResponse([DBusUint32(shown.length)]);
      case 'CloseNotification':
        closed.add(call.values.single.asUint32());
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}

void main() {
  testWidgets('focus follows desktop lifecycle; disposed alerts are inert', (tester) async {
    final alerts = SystemAlerts();
    expect(alerts.supported, Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(alerts.focused, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(alerts.focused, isTrue);
    final show = alerts.show(id: 'a', title: 't', body: 'b', onClick: () => fail('stale click'));
    alerts.dispose();
    await show;
    expect(await alerts.requestPermission(), isFalse);
    await alerts.dismiss('a');
  });

  test('private D-Bus: default action, safe text, server handles and stale clicks', () async {
    final bus = DBusServer();
    final address = await bus.listenAddress(DBusAddress.unix(dir: Directory.systemTemp));
    addTearDown(bus.close);
    final service = DBusClient(address);
    addTearDown(service.close);
    final daemon = _Daemon();
    await service.requestName(_name);
    await service.registerObject(daemon);
    final clicked = Completer<int>();
    final alerts = LinuxAlerts((id, click) {
      if (click) clicked.complete(id);
    }, client: DBusClient(address));
    addTearDown(alerts.dispose);
    expect(await alerts.ready(), isTrue);
    await alerts.show(37, 'Title', '<b>&');
    await alerts.show(81, 'Next', 'Text');
    expect(daemon.shown.first[4].asString(), '&lt;b&gt;&amp;');
    expect(daemon.shown.first[5].asStringArray().first, 'default');
    await alerts.dismiss(37);
    expect(daemon.closed, [1]);
    for (final id in [1, 2]) {
      await daemon.emitSignal(_name, 'ActionInvoked', [DBusUint32(id), DBusString('default')]);
    }
    expect(await clicked.future.timeout(const Duration(seconds: 3)), 81);
  }, skip: !Platform.isLinux);
}
