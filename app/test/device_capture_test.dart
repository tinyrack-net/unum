import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/device/capture.dart';
import 'package:unum_app/src/device/device_link.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:unum_app/src/pages/capture_renderer.dart';

import 'support/arrives.dart';

const id = '4e263803-473f-4bca-bae8-027a8c04b030';
const other = '84a69c46-7b3d-46e0-9c37-970bcfa2eb04';
const start = {
  'type': 'capture_start',
  'id': id,
  'width': 390,
  'height': 844,
  'dark': true,
  'bundle': {'internet': false},
};
const failed = {'type': 'capture_result', 'id': id, 'ok': false, 'jpeg': '', 'info': <String, dynamic>{}};
const offered = {'type': 'capture_available', 'enabled': true};
const off = {'type': 'capture_available', 'enabled': false};
const packet = {'type': 'capture_request', 'id': id, 'packet': 'one'};

class _Renderer extends CaptureRenderer {
  int cancelled = 0;
  @override
  void cancel() => cancelled++;
  @override
  Future<({String jpeg, Map<String, dynamic> info})> render({
    required String id,
    required Map<String, dynamic> bundle,
    required int width,
    required int height,
    required bool dark,
    required Future<String> Function(String) request,
  }) async {
    final replies = await Future.wait([request('one'), request('two')]);
    return (
      jpeg: 'image',
      info: {
        'replies': replies,
        'size': [width, height],
        'dark': dark,
        'bundle': bundle,
      },
    );
  }
}

class _Feature extends CaptureFeature {
  _Feature(_Renderer renderer, {this.supported = true, super.timeout})
    : super(createRenderer: () => renderer);
  final bool supported;
  @override
  Future<bool> isSupported() async => supported;
}

class _Host extends LocalServer {
  _Host(int port) : super(port: port, executable: 'unused');
  @override
  bool running = true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'device.feature.capsule_capture': true}));
  test('unsupported native renderer does not appear in settings', () async {
    final link = DeviceLink([_Feature(_Renderer(), supported: false)]);
    addTearDown(link.dispose);
    await link.init();
    expect(link.features, isEmpty);
  });
  test('timeout cancels pending bridge and returns only a generic failure', () async {
    final renderer = _Renderer();
    final feature = _Feature(renderer, timeout: Duration.zero);
    final frames = <Map>[];
    await feature.start(start, frames.add);
    expect(frames, [packet, failed]);
    expect(renderer.cancelled, 1);
    expect(feature.busy, isFalse);
  });
  test('local opt-in, serialized wire, cancellation and login boundaries', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = StreamIterator(server.asyncMap(WebSocketTransformer.upgrade));
    final renderer = _Renderer();
    final feature = _Feature(renderer);
    final link = DeviceLink([feature]);
    late WebSocket socket;
    late StreamIterator<dynamic> incoming;
    addTearDown(() async {
      link.dispose();
      await sockets.cancel();
      await server.close(force: true);
    });
    await link.init();
    expect(feature.tool, isNull);
    await link.set(feature, true);
    expect(link.enabled(feature), isFalse);
    final config = CoreConfig(baseUrl: 'http://127.0.0.1:${server.port}', token: 'test');
    void send(Map frame) => socket.add(jsonEncode(frame));
    Future<Map> next() async {
      expect(await arrives(incoming.moveNext(), 'device frame'), isTrue);
      return jsonDecode(incoming.current as String) as Map;
    }

    Future<void> connected(bool enabled) async {
      expect(await arrives(sockets.moveNext(), 'device connection'), isTrue);
      socket = sockets.current;
      incoming = StreamIterator(socket);
      final hello = await next();
      expect(hello['type'], 'hello');
      expect(hello['tools'], isEmpty);
      expect(await next(), enabled ? offered : off);
    }

    final child = _Host(server.port)..browser = 'http://127.0.0.1:9222';
    final local = CoreConfig(baseUrl: config.baseUrl, token: config.token, local: true);
    link.connectTo(local, host: child);
    await connected(true);
    expect(link.settingsFeatures, isEmpty);
    send(start);
    expect(await next(), packet);
    link.connectTo(config);
    await connected(false);
    expect(link.busy, isFalse);
    expect(link.settingsFeatures, contains(feature));
    link.connectTo(local, host: _Host(server.port + 1));
    await connected(false);
    link.connectTo(local, host: _Host(server.port)..backend = BrowserBackend.embedded);
    await connected(false);
    child.backend = BrowserBackend.cdp;
    link.connectTo(local, host: child);
    await connected(false);
    expect(link.settingsFeatures, isEmpty);
    link.connectTo(config);
    await connected(false);
    send(offered);
    send(start);
    expect(await next(), failed);
    await link.set(feature, true);
    expect(await next(), offered);
    send(start);
    expect(await next(), packet);
    expect(link.busy, isTrue);
    send({...start, 'id': other});
    expect(await next(), {...failed, 'id': other});
    send({'type': 'capture_reply', 'id': other, 'reply': 'wrong'});
    send({'type': 'capture_reply', 'id': id, 'reply': 'first'});
    expect(await next(), {...packet, 'packet': 'two'});
    send({'type': 'capture_reply', 'id': id, 'reply': 'second'});
    expect(await next(), {
      'type': 'capture_result',
      'id': id,
      'ok': true,
      'jpeg': 'image',
      'info': {
        'replies': ['first', 'second'],
        'size': [390, 844],
        'dark': true,
        'bundle': start['bundle'],
      },
    });
    send(start);
    expect(await next(), packet);
    send({'type': 'cancel', 'id': id});
    send(start);
    expect(await next(), packet);
    await link.set(feature, false);
    expect(await next(), failed);
    expect(await next(), off);
    expect(link.busy, isFalse);
    await link.set(feature, true);
    expect(await next(), offered);
    send(start);
    expect(await next(), packet);
    final before = renderer.cancelled;
    await socket.close();
    await connected(true);
    expect(renderer.cancelled, before + 1);
    send(start);
    expect(await next(), packet);
    link.connectTo(CoreConfig(baseUrl: '${config.baseUrl}/different', token: config.token));
    expect(link.busy, isFalse);
    await connected(false);
    await link.set(feature, true);
    expect(await next(), offered);
    link.connectTo(CoreConfig(baseUrl: '${config.baseUrl}/different', token: 'new-login'));
    await connected(false);
    await link.set(feature, true);
    expect(await next(), offered);
    send(start);
    expect(await next(), packet);
    link.connectTo(null);
    expect(link.enabled(feature), isFalse);
    expect(link.busy, isFalse);
  });
}
