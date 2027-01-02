import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/chat/drafts.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings.dart';
import 'package:unum_app/src/connect/mobile_push.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/notifications/preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const channel = MethodChannel('net.tinyrack.unum/connect_tls');
const server = '12345678-1234-4234-8234-123456789abc';
const account = '12345678-1234-1234-8234-123456789abd';
const login = '12345678-1234-4234-8234-123456789abe';
const device = '12345678-1234-4234-8234-123456789ab1';
const id = '12345678-1234-4234-8234-123456789abf';
const fields = {'serverId': server, 'accountId': account, 'sessionId': login};
const direct = CoreConfig(baseUrl: 'https://example.invalid/prefix', token: 'mock-login');
int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
Map<String, Object?> event(int n) => {
  'v': 1,
  'event_id': '12345678-1234-4234-8234-123456789ac$n',
  'server_id': server,
  'account_id': account,
  'session_id': login,
  'conversation_id': id,
  'revision': 3,
  'event': 'waiting',
  'issued_at': now() - 1,
  'expires_at': now() + 120,
};

class _Socket extends Fake implements WebSocketChannel, WebSocketSink {
  _Socket(String frame) : stream = Stream.value(frame);
  @override
  final Stream<String> stream;
  @override
  WebSocketSink get sink => this;
  @override
  Future<void> get ready async {}
  @override
  Future<void> close([int? code, String? reason]) async {}
}

// Exercise AppSession's real direct login path without a network, disk drafts
// or desktop feature runtime.
class _OfflineActivity extends ActivityStore {
  @override
  void connect(CoreApi? api) {}
}

class _Login extends AppSession {
  _Login(this.api) : super.demo();
  @override
  final CoreApi api;
  final _activity = _OfflineActivity();
  @override
  ActivityStore get activity => _activity;
  @override
  late final drafts = ChatDraftStore(api);
  @override
  Future<void> refreshConversations() async {}
}

class BrokerFixture {
  BrokerFixture({this.connect = false, AlertPreferences? preferences})
    : prefs = preferences ?? AlertPreferences() {
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    messenger.setMockMethodCallHandler(channel, handle);
    api = connect
        ? CoreApi(CoreConfig.connect(client))
        : CoreApi(
            direct,
            client: MockClient((request) async {
              requests.add(request);
              if (request.url.path == '/prefix/api/me') {
                return http.Response(
                  jsonEncode({
                    'id': account,
                    'email': 'a@example.test',
                    'display_name': 'A',
                    'role': 'user',
                    'status': 'active',
                  }),
                  200,
                );
              }
              final (status, body) = await respond(
                request.method,
                request.body.isEmpty ? null : jsonDecode(request.body),
              );
              return http.Response(body == null ? '' : jsonEncode(body), status);
            }),
          );
    push = create();
  }
  final bool connect;
  final AlertPreferences prefs;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final actions = <String>[];
  final requests = <http.Request>[];
  final puts = <Map>[];
  final opens = <String>[];
  final sockets = <String>[];
  final input = StreamController<ConnectStreamFrame>();
  bool available = true,
      supported = true,
      permission = true,
      authorized = true,
      live = true,
      commit = true,
      pending = false,
      prepare = true,
      uncertain = false;
  int statusCode = 200;
  String? reason;
  String? local, remote;
  String providerServer = server;
  int revision = 3;
  Object? tap;
  void Function()? onRead;
  Completer<void>? wait;
  late CoreApi api;
  late MobilePush push;
  Map get snapshot => {
    'type': 'snapshot',
    'activities': [
      {'id': id, 'state': 'waiting', 'revision': revision, 'read_seq': 0, 'result_seq': 0},
    ],
  };
  Future<(int, Map?)> respond(String method, Map? body) async {
    actions.add(method);
    if (method == 'DELETE') {
      remote = null;
      return (204, null);
    }
    if (method == 'GET') {
      if (reason != null) return (statusCode, {'available': false, 'reason': reason});
      if (statusCode != 200) return (statusCode, null);
      return (
        200,
        {
          'available': available,
          'server_id': providerServer,
          'account_id': account,
          'session_id': login,
          'pending': pending,
          'device_id': remote,
          'expires_at': remote == null ? null : now() + 100000,
        },
      );
    }
    puts.add(body!);
    await wait?.future;
    if (uncertain) return (503, null);
    remote = puts.length == 1 ? device : id;
    return (
      201,
      {
        'device_id': remote,
        'expires_at': now() + 100000,
        'wrapped_key': base64Url.encode(Uint8List(256)).replaceAll('=', ''),
      },
    );
  }

  late final client = ConnectReadClient(
    origin: CoreConfig.connectOrigin,
    frames: input.stream,
    sendFrame: (f) async {
      if (f.kind != ConnectStreamKind.open) return;
      final open = jsonDecode(utf8.decode(f.payload));
      void emit(ConnectStreamKind kind, Object? value) => input.add(
        ConnectStreamFrame(
          id: f.id,
          kind: kind,
          payload: value == null ? Uint8List(0) : utf8.encode(jsonEncode(value)),
        ),
      );
      if (open['socket'] != null) {
        sockets.add(open['socket']);
        onRead?.call();
        emit(ConnectStreamKind.response, {'status': 101});
        emit(ConnectStreamKind.text, snapshot);
        return;
      }
      final (status, body) = await respond((open['notifications'] as String).toUpperCase(), open['body']);
      emit(ConnectStreamKind.response, {'status': status});
      if (body != null) emit(ConnectStreamKind.data, body);
      emit(ConnectStreamKind.finish, null);
    },
  );
  MobilePush create({String owner = account}) => MobilePush(
    preferences: prefs,
    accountId: owner,
    expected: connect ? (serverId: server, sessionId: login) : null,
    currentApi: () => live ? api : null,
    open: opens.add,
    directSocket: (uri) {
      sockets.add(uri.toString());
      onRead?.call();
      return _Socket(jsonEncode(snapshot));
    },
  );
  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    actions.add(call.method);
    switch (call.method) {
      case 'brokerAvailable':
        return supported;
      case 'brokerAuthorized':
        return authorized;
      case 'requestBrokerPermission':
        return permission;
      case 'prepareBroker':
        return prepare
            ? {
                'provider': 'fcm',
                'attempt': id,
                'publicKey': Uint8List(270),
                'token': Uint8List.fromList(ascii.encode('mock-fcm')),
              }
            : null;
      case 'commitBroker':
        if (commit) local = call.arguments['deviceId'];
        return commit;
      case 'brokerState':
        return local;
      case 'consumeBrokerTap':
        return tap;
      case 'updateBroker':
        return true;
      case 'clearBroker':
        local = null;
        return true;
      default:
        throw MissingPluginException();
    }
  }

  Future<void> signal([String name = 'pushTapAvailable']) =>
      messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(MethodCall(name)), null);
  Future<void> enable() async {
    await push.start();
    expect(push.enabled, isFalse);
    expect(await push.requestPermission(), isTrue);
    await push.setEnabled(true);
  }

  void dispose() {
    push.dispose();
    prefs.dispose();
    if (connect) client.close();
    unawaited(input.close());
    messenger.setMockMethodCallHandler(channel, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BrokerFixture f;
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'alerts.enabled': true,
      'connect.push.provider-v2.legacy': true,
    }),
  );
  tearDown(() => f.dispose());
  test('immutable native channel bytes still commit a successful registration', () async {
    f = BrokerFixture();
    f.messenger.setMockMessageHandler(channel.name, (message) async {
      final call = channel.codec.decodeMethodCall(message);
      final response = await f.handle(call);
      return channel.codec.encodeSuccessEnvelope(response).asUnmodifiableView();
    });
    await f.enable();
    expect(f.push.enabled, isTrue);
    expect(f.puts, hasLength(1));
    expect(f.actions, contains('commitBroker'));
    expect(f.actions, isNot(contains('clearBroker')));
  });
  test('direct login attaches a broker without switching config, token, origin or route', () async {
    f = BrokerFixture();
    final app = _Login(f.api)
      ..mobileNotifications = true
      ..config = direct.withToken(null);
    addTearDown(app.dispose);
    await app.signedIn(direct.token!);
    final config = app.config;
    await pumpEventQueue();
    final owner = app.linkNotifications.value!;
    expect(owner.enabled, isFalse);
    expect(await owner.requestPermission(), isTrue);
    await owner.setEnabled(true);
    expect(owner.enabled, isTrue);
    expect(app.config, same(config));
    expect(app.accountId, account);
    expect(app.stage, AppStage.ready);
    expect(app.isConnect, isFalse);
    final saved = await SettingsStore().load();
    expect((saved?.baseUrl, saved?.token), (direct.baseUrl, direct.token));
    app.config = direct.withToken('other-login');
    await pumpEventQueue();
    expect(app.linkNotifications.value, isNull);
    expect(f.local, isNull);
    expect(f.remote, isNull);
  });
  for (final link in [false, true]) {
    test('opt-in, authenticated registration, policy, rotation, revocation (link=$link)', () async {
      f = BrokerFixture(connect: link);
      final config = f.api.config;
      await f.push.start();
      await f.push.setEnabled(true);
      f.permission = false;
      expect(await f.push.requestPermission(), isFalse);
      await f.push.setEnabled(true);
      expect(f.actions, ['brokerAvailable', 'GET', 'requestBrokerPermission']);
      f.permission = true;
      expect(await f.push.requestPermission(), isTrue);
      await f.push.setEnabled(true);
      expect(f.push.enabled, isTrue);
      expect(
        f.actions,
        containsAllInOrder([
          'requestBrokerPermission',
          'brokerAuthorized',
          'prepareBroker',
          'brokerAuthorized',
          'PUT',
          'commitBroker',
        ]),
      );
      expect(f.calls.singleWhere((c) => c.method == 'prepareBroker').arguments, {
        ...fields,
        'consent': 'push-v2',
      });
      final args = f.calls.last.arguments as Map;
      expect(args['expiresAt'], inInclusiveRange(now() + 86398, now() + 86400));
      expect(args['wrappedKey'], hasLength(256));
      expect(f.puts.single['previous'], isNull);
      await f.prefs.setWaiting(false);
      await f.push.update();
      expect(f.calls.last.arguments['waiting'], isFalse);
      await f.push.refresh();
      expect(f.puts, hasLength(1));
      await f.signal('brokerTokenChanged');
      expect(f.puts.last['previous'], device);
      expect(f.api.config, same(config));
      await f.push.setEnabled(false);
      expect(f.actions.sublist(f.actions.length - 2), ['clearBroker', 'DELETE']);
      expect(f.push.enabled, isFalse);
      if (!link) {
        for (final request in f.requests) {
          expect(request.url.path, '/prefix/api/connect/notifications');
          expect(request.headers['authorization'], 'Bearer mock-login');
        }
      } else {
        expect(config.token, isNull);
        expect(f.requests, isEmpty);
      }
    });
    test('cold and warm taps require a fresh bound snapshot (link=$link)', () async {
      f = BrokerFixture(connect: link);
      await f.enable();
      f.push.dispose();
      f.push = f.create();
      f.tap = event(1);
      await f.push.start();
      expect(f.opens, [id]);
      await f.signal();
      expect(f.opens, [id]);
      f.revision = 4;
      f.tap = event(2);
      await f.signal();
      f.revision = 3;
      await f.signal();
      for (final key in ['session_id', 'account_id', 'server_id', 'action']) {
        f.tap = {...event(3), key: id};
        await f.signal();
      }
      f.tap = event(4);
      f.onRead = () => f.live = false;
      await f.signal();
      expect(f.opens, [id]);
      expect(
        f.sockets,
        List.filled(3, link ? '/api/events?sparse=true' : direct.activityStream().toString()),
      );
      expect(f.puts, hasLength(1));
    });
  }
  for (final paired in [false, true]) {
    test('provider switch requires new consent and never rebinds a QR session (paired=$paired)', () async {
      f = BrokerFixture(connect: paired);
      await f.enable();
      f.providerServer = '98765432-1234-4234-8234-123456789abc';
      f.remote = null;
      await f.push.refresh();
      expect(f.push.enabled, isFalse);
      expect(f.push.canEnable, !paired);
      await f.signal('brokerTokenChanged');
      expect(f.puts, hasLength(1));
      expect(f.actions, isNot(contains('DELETE')));
      if (!paired) {
        expect(f.local, isNull);
        expect(await f.push.requestPermission(), isTrue);
        await f.push.setEnabled(true);
        expect(f.push.enabled, isTrue);
        expect(f.puts.last['previous'], isNull);
      }
    });
  }
  test('no prompts for unavailable servers or missing plugins', () async {
    f = BrokerFixture(connect: true)..available = false;
    await f.push.start();
    f.messenger.setMockMethodCallHandler(channel, null);
    await f.push.refresh();
    expect(f.push.supported, isFalse);
    expect(await f.push.requestPermission(), isFalse);
    expect(f.puts, isEmpty);
  });
  test('local requirements are distinct from a server refusal', () async {
    f = BrokerFixture()..supported = false;
    await f.push.start();
    expect(f.push.availability, PushAvailability.localUnsupported);
    expect(await f.push.requestPermission(), isFalse);
    expect(f.actions, ['brokerAvailable']);
  });
  for (final link in [false, true]) {
    for (final code in [400, 404, 503]) {
      test('first GET $code is retryable without prompting (link=$link)', () async {
        f = BrokerFixture(connect: link)..statusCode = code;
        await f.push.start();
        expect(f.push.statusFailed, isTrue);
        expect(await f.push.requestPermission(), isFalse);
        f.statusCode = 200;
        await f.push.refresh();
        expect(f.push.canEnable, isTrue);
        expect(f.actions, ['brokerAvailable', 'GET', 'brokerAvailable', 'GET']);
      });
    }
    test('unbound status preserves consent and only HTTP 200 conveys a reason (link=$link)', () async {
      f = BrokerFixture(connect: link);
      await f.enable();
      f.statusCode = 404;
      f.reason = 'disabled_by_admin';
      await f.push.refresh();
      expect(f.push.statusFailed, isTrue);
      expect(f.push.enabled, isTrue);
      f.statusCode = 200;
      for (final (reason, availability) in [
        ('disabled_by_admin', PushAvailability.disabledByAdmin),
        ('unsupported', PushAvailability.unsupported),
        ('other', PushAvailability.failed),
      ]) {
        f.reason = reason;
        await f.push.refresh();
        expect(f.push.availability, availability);
        expect(f.push.enabled, isFalse);
        expect(await f.push.requestPermission(), isFalse);
        await f.signal('brokerTokenChanged');
      }
      f.reason = null;
      await f.push.refresh();
      expect(f.push.enabled, isTrue);
      expect(f.local, device);
      expect(f.puts, hasLength(1));
      expect(f.actions, isNot(contains('DELETE')));
      expect(f.actions, isNot(contains('clearBroker')));
    });
  }
  test('status failure blocks opt-in until a confirmed read, without replay', () async {
    f = BrokerFixture();
    await f.push.start();
    expect(await f.push.requestPermission(), isTrue);
    f.statusCode = 503;
    await f.push.refresh();
    expect(f.push.statusFailed, isTrue);
    expect(await f.push.requestPermission(), isFalse);
    f.statusCode = 200;
    await f.push.refresh();
    expect(f.push.canEnable, isTrue);
    await f.push.setEnabled(true);
    expect(f.puts, isEmpty);
  });
  test('revoked server permission hides controls and clears a previously active device', () async {
    f = BrokerFixture();
    await f.enable();
    f.available = false;
    await f.push.refresh();
    expect(f.push.enabled, isFalse);
    expect(f.push.supported, isFalse);
    expect(f.local, isNull);
    expect(await f.push.requestPermission(), isFalse);
  });
  test('pending or uncertain writes are never replayed', () async {
    f = BrokerFixture()..uncertain = true;
    await f.enable();
    expect(f.push.registration, PushRegistration.unknown);
    f.pending = true;
    await f.push.refresh();
    expect(f.push.registration, PushRegistration.pending);
    expect(await f.push.requestPermission(), isFalse);
    await f.signal('brokerTokenChanged');
    expect(f.puts, hasLength(1));
  });
  test('OS authorization revoked before prepare or after registration', () async {
    f = BrokerFixture()..authorized = false;
    await f.enable();
    expect(f.puts, isEmpty);
    expect(f.actions, isNot(contains('prepareBroker')));
    f.authorized = true;
    expect(await f.push.requestPermission(), isTrue);
    await f.push.setEnabled(true);
    f.authorized = false;
    await f.push.refresh();
    expect(f.push.enabled, isFalse);
    expect(f.local, isNull);
    expect(f.remote, isNull);
    await f.signal('brokerTokenChanged');
    expect(f.puts, hasLength(1));
  });
  test('an inactive account cannot inherit consent or commit a late result', () async {
    f = BrokerFixture()..wait = Completer<void>();
    final task = f.enable();
    await pumpEventQueue();
    expect(f.puts, hasLength(1));
    await f.push.logout();
    f.wait!.complete();
    await task;
    expect(f.actions, isNot(contains('commitBroker')));
    f.push.dispose();
    f.push = f.create(owner: id);
    await f.push.start();
    expect(f.push.enabled, isFalse);
    expect(f.push.supported, isFalse);
  });
  test('offline cleanup is scoped by exact direct login and account', () async {
    f = BrokerFixture();
    await f.enable();
    await MobilePush.clearStored(direct.withToken('other'));
    await MobilePush.clearStored(direct, account: id);
    expect(f.local, device);
    await MobilePush.clearStored(direct, account: account);
    expect(f.local, isNull);
    expect(f.calls.last.arguments, fields);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('notifications.')), isEmpty);
  });
  test('failed native commit leaves no active registration and requires reset', () async {
    f = BrokerFixture()..commit = false;
    await f.enable();
    expect(f.push.enabled, isFalse);
    expect(f.push.canResetGrant, isTrue);
    expect(await f.push.requestPermission(), isFalse);
    await f.push.setEnabled(false);
    expect(f.remote, isNull);
  });
}
