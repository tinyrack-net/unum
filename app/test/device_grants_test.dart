import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/device/device_link.dart';
import 'package:unum_app/src/device/location.dart';

import 'support/arrives.dart';

class _Location extends LocationFeature {
  Completer<bool>? permission;
  @override
  Future<bool> isSupported() async => true;
  @override
  Future<bool> setEnabled(bool enabled) async => permission == null ? enabled : await permission!.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('first hello and late OS decisions respect the authenticated account', () async {
    SharedPreferences.setMockInitialValues({'device.feature.location': true});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = StreamIterator(server.asyncMap(WebSocketTransformer.upgrade));
    final location = _Location();
    final link = DeviceLink([location]);
    addTearDown(() async {
      link.dispose();
      await sockets.cancel();
      await server.close(force: true);
    });
    await link.init();
    await link.set(location, true);
    expect(link.enabled(location), isFalse);
    Future<void> login(String id, String token, {bool granted = false}) async {
      final config = CoreConfig(baseUrl: 'http://127.0.0.1:${server.port}', token: token);
      link.connectTo(config, accountId: id);
      expect(link.enabled(location), granted);
      expect(await arrives(sockets.moveNext(), 'device connection'), isTrue);
      final socket = sockets.current;
      final incoming = StreamIterator(socket);
      expect(await arrives(incoming.moveNext(), 'device frame'), isTrue);
      final hello = jsonDecode(incoming.current as String) as Map;
      expect(hello['type'], 'hello');
      expect((hello['tools'] as List).map((t) => t['name']), granted ? ['location'] : isEmpty);
      addTearDown(incoming.cancel);
    }

    await login('a', 'first');
    await link.set(location, true);
    expect(link.enabled(location), isTrue);
    await login('b', 'second');
    location.permission = Completer<bool>();
    final pending = link.set(location, true);
    await login('c', 'third');
    location.permission!.complete(true);
    await pending;
    expect(link.enabled(location), isFalse);
    await login('b', 'fourth');
    await login('a', 'renewed', granted: true);
    link.connectTo(null);
    expect(link.enabled(location), isFalse);
  });
}
