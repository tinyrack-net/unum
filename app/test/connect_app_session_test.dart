import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/session.dart';

class _Peer {
  final input = StreamController<ConnectStreamFrame>();
  final opens = <String>[];
  int status = 200, protocol = appProtocolVersion;
  String id = 'verified';
  bool active = true;
  bool hold = false;
  late final config = CoreConfig.connect(
    ConnectReadClient(
      origin: CoreConfig.connectOrigin,
      frames: input.stream,
      sendFrame: (frame) async {
        if (frame.kind != ConnectStreamKind.open) return;
        final open = jsonDecode(utf8.decode(frame.payload)) as Map;
        final path = open.values.single as String;
        opens.add(path);
        void reply(ConnectStreamKind kind, [Object? data]) => input.add(
          ConnectStreamFrame(
            id: frame.id,
            kind: kind,
            payload: utf8.encode(data == null ? '' : jsonEncode(data)),
          ),
        );
        if (path == '/api/events?sparse=true') {
          reply(ConnectStreamKind.response, {'status': 101});
          return;
        }
        if (hold) return;
        reply(ConnectStreamKind.response, {'status': status});
        if (status == 200) {
          reply(
            ConnectStreamKind.data,
            open['notifications'] == 'get'
                ? {
                    'available': true,
                    'server_id': '12345678-1234-4234-8234-123456789abc',
                    'account_id': id,
                    'session_id': '12345678-1234-4234-8234-123456789abe',
                  }
                : path == '/api/me'
                ? {
                    'id': id,
                    'email': 'a@example.test',
                    'display_name': 'A',
                    'role': 'user',
                    'status': active ? 'active' : 'disabled',
                  }
                : path == '/api/status'
                ? {
                    'name': 'Protected',
                    'version': '1.0.0',
                    'configured': true,
                    'auth': {'mode': 'password'},
                    'protocol_version': protocol,
                    'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
                  }
                : {'items': []},
          );
        }
        reply(ConnectStreamKind.finish);
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const saved = {'core.url': 'https://direct.example.test', 'core.token': 'mock-direct', 'core.local': false};
  late _Peer peer;
  late AppSession app;
  setUp(() {
    SharedPreferences.setMockInitialValues(saved);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
      (_) async => null,
    );
    peer = _Peer();
    app = AppSession()..stage = AppStage.connect;
  });
  tearDown(() async {
    app.dispose();
    await peer.input.close();
    final prefs = await SharedPreferences.getInstance();
    expect({for (final key in prefs.getKeys()) key: prefs.get(key)}, saved);
  });

  test('requires a successful native commit after account validation', () async {
    var calls = 0;
    final accepted = await app.openConnect(
      peer.config,
      expectedAccount: peer.id,
      beforeCommit: () async {
        calls++;
        expect(peer.opens, ['/api/me', '/api/status']);
        expect(app.hasSession, isFalse);
        return false;
      },
    );
    expect(accepted, isFalse);
    expect(calls, 1);
    expect(app.hasSession, isFalse);
  });
  test('a mismatched server cannot commit a protected login', () async {
    peer.protocol++;
    var committed = false;
    expect(await app.openConnect(peer.config, beforeCommit: () async => committed = true), isFalse);
    expect(committed, isFalse);
    expect(peer.opens, ['/api/me', '/api/status']);
    expect(app.hasSession, isFalse);
    expect(peer.input.hasListener, isFalse);
  });
  test('an incompatible saved direct login does not block a new QR pairing', () async {
    final backend = DemoBackend('chat.new', const {});
    backend.status['protocol_version'] = appProtocolVersion + 1;
    await app.open(CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend));
    expect(app.stage, AppStage.connect);
    expect(app.hasSession, isFalse);
    expect(await app.openConnect(peer.config), isTrue);
    await pumpEventQueue();
    expect(app.accountId, peer.id);
    expect(app.stage, AppStage.ready);
    expect(app.error, isNull);
  });

  test('a live incompatible protected session releases routes without unlinking', () async {
    expect(await app.openConnect(peer.config), isTrue);
    await pumpEventQueue();
    var cleared = false, stopped = false;
    app.clearProtectedSession = () async {
      cleared = true;
    };
    app.onConnectDispose = () => stopped = true;
    peer.protocol++;
    app.checkConnection();
    await pumpEventQueue();
    expect(stopped, isTrue);
    expect(cleared, isFalse);
    expect(app.clearProtectedSession, isNull);
    expect(app.stage, AppStage.connect);
    expect(app.hasSession, isFalse);
    expect(app.config, isNull);
    expect(peer.input.hasListener, isFalse);
    expect(app.recovery.active, isFalse);
  });

  test('wrong account cannot register a resume reference', () async {
    var touched = false;
    expect(
      await app.openConnect(
        peer.config,
        expectedAccount: 'other',
        beforeCommit: () async {
          touched = true;
          return true;
        },
      ),
      isFalse,
    );
    expect(touched, isFalse);
  });
  test('logout clears only the accepted registration, exactly once', () async {
    var clears = 0;
    expect(
      await app.openConnect(peer.config, expectedAccount: peer.id, beforeCommit: () async => true),
      isTrue,
    );
    app.clearProtectedSession = () async {
      clears++;
    };
    await app.signOut();
    await app.signOut();
    expect(clears, 1);
    expect(app.hasSession, isFalse);
  });

  test('verified tokenless account, protected sidebar and events, local sign-out', () async {
    expect(await app.openConnect(peer.config), isTrue);
    await pumpEventQueue();
    expect(app.stage, AppStage.ready);
    expect(app.hasSession, isTrue);
    expect(app.isConnect, isTrue);
    expect(app.config!.token, isNull);
    expect(app.accountId, 'verified');
    expect(app.preferenceScope, isNotEmpty);
    expect(app.developerActive, isFalse);
    expect(app.device.link.online, isFalse);
    await expectLater(app.setDeveloper(true), throwsStateError);
    expect(app.status?.name, 'Protected');
    expect(app.projects, isEmpty);
    expect(app.conversations, isEmpty);
    expect(peer.opens.first, '/api/me');
    expect(
      peer.opens.skip(1),
      unorderedEquals([
        '/api/events?sparse=true',
        '/api/status',
        '/api/projects?limit=100',
        '/api/conversations/page?limit=50',
      ]),
    );
    await app.signOut();
    expect(app.hasSession, isFalse);
    expect(app.accountId, isNull);
    expect(app.stage, AppStage.connect);
    expect(peer.input.hasListener, isFalse);
  });
  test('a different authenticated account must not replace the paired account', () async {
    expect(await app.openConnect(peer.config, expectedAccount: 'other'), isFalse);
    expect(app.hasSession, isFalse);
    expect(peer.opens, ['/api/me']);
    expect(peer.input.hasListener, isFalse);
  });
  for (final invalid in ['404', 'disabled', 'empty']) {
    test('rejects $invalid without legacy fallback', () async {
      if (invalid == '404') peer.status = 404;
      if (invalid == 'disabled') peer.active = false;
      if (invalid == 'empty') peer.id = ' ';
      expect(await app.openConnect(peer.config), isFalse);
      expect(app.config, isNull);
      expect(app.stage, AppStage.connect);
      expect(peer.opens, ['/api/me']);
      expect(peer.input.hasListener, isFalse);
    });
  }
  for (final invalid in ['401', 'different account']) {
    test('protected probe expires on $invalid', () async {
      expect(await app.openConnect(peer.config), isTrue);
      await pumpEventQueue();
      if (invalid == '401') {
        peer.status = 401;
      } else {
        peer.id = 'changed';
      }
      await app.unauthorized();
      await pumpEventQueue();
      expect(peer.opens.last, '/api/me');
      expect(app.stage, AppStage.connect);
      expect(app.config, isNull);
      expect(app.error, isNotNull);
      expect(app.recovery.active, isFalse);
    });
  }
  test('cancel closes pending read before activation', () async {
    peer.hold = true;
    final pending = app.openConnect(peer.config);
    await pumpEventQueue();
    expect(peer.opens, ['/api/me']);
    expect(app.config, isNull);
    app.cancelConnect();
    expect(await pending, isFalse);
    expect(app.hasSession, isFalse);
    expect(peer.input.hasListener, isFalse);
  });
  test('late verification does not activate a dismissed flow', () async {
    var current = true;
    final pending = app.openConnect(peer.config, current: () => current);
    current = false;
    expect(await pending, isFalse);
    expect(app.hasSession, isFalse);
    expect(peer.input.hasListener, isFalse);
  });

  _Peer fresh() {
    final next = _Peer();
    addTearDown(() async {
      next.config.connectClient!.close();
      await next.input.close();
    });
    return next;
  }

  Future<bool> replace(
    _Peer next, {
    CoreConfig? previous,
    bool Function()? current,
    String id = 'verified',
  }) => app.replaceConnect(
    next.config,
    previous: previous ?? app.config!,
    expectedAccount: id,
    current: current ?? () => true,
  );

  test('mobile handoff reuses one owner, rechecks status and never requests permission', () async {
    const channel = MethodChannel('net.tinyrack.unum/connect_tls');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'brokerAvailable';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    peer.id = '12345678-1234-4234-8234-123456789abd';
    app.mobileNotifications = true;
    expect(
      await app.openConnect(
        peer.config,
        pushBinding: (
          serverId: '12345678-1234-4234-8234-123456789abc',
          sessionId: '12345678-1234-4234-8234-123456789abe',
        ),
      ),
      isTrue,
    );
    await pumpEventQueue();
    final owner = app.linkNotifications.value!;
    expect(owner.supported, isTrue);
    final next = fresh()..id = peer.id;
    expect(await replace(next, id: peer.id), isTrue);
    await pumpEventQueue();
    expect(app.linkNotifications.value, same(owner));
    expect(peer.opens.where((path) => path == 'get'), hasLength(1));
    expect(next.opens.where((path) => path == 'get'), hasLength(1));
    expect(calls, ['brokerAvailable', 'brokerAvailable']);
    await app.signOut();
    expect(app.linkNotifications.value, isNull);
  });

  test('verified handoff keeps mounted state and resumes only sidebar and activity reads', () async {
    expect(await app.openConnect(peer.config), isTrue);
    await pumpEventQueue();
    final previous = app.config!;
    var stops = 0;
    app.onConnectDispose = () => stops++;
    final scope = app.preferenceScope;
    final drafts = app.drafts;
    final queries = app.queries;
    final network = app.activity.networkChange.value;
    app.openSidebarChat = 'mounted';
    app.recovery.start(immediate: true);
    final next = fresh();
    final pending = replace(next);
    expect(app.config, same(previous));
    expect(peer.input.hasListener, isTrue);
    expect(await pending, isTrue);
    await pumpEventQueue();
    expect(app.config!.connectClient, same(next.config.connectClient));
    expect(app.api.config, same(app.config));
    expect(app.queries, isNot(same(queries)));
    expect(app.drafts, same(drafts));
    expect(app.openSidebarChat, 'mounted');
    expect(app.preferenceScope, scope);
    expect(app.accountId, 'verified');
    expect(app.stage, AppStage.ready);
    expect(app.recovery.active, isFalse);
    expect(app.device.link.online, isFalse);
    expect(app.developerActive, isFalse);
    expect(app.activity.networkChange.value, network + 1);
    expect(peer.input.hasListener, isFalse);
    expect(next.opens.first, '/api/me');
    expect(
      next.opens.skip(1),
      unorderedEquals([
        '/api/events?sparse=true',
        '/api/status',
        '/api/projects?limit=100',
        '/api/conversations/page?limit=50',
      ]),
    );
    final stale = fresh();
    expect(await replace(stale, previous: previous), isFalse);
    expect(stale.opens, isEmpty);
    expect(stale.input.hasListener, isFalse);
    expect(next.input.hasListener, isTrue);
    expect(stops, 0);
    await app.signOut();
    expect(stops, 1);
    expect(app.onConnectDispose, isNull);
    expect(next.input.hasListener, isFalse);
  });

  test('handoff cannot sign in or replace a direct configuration', () async {
    final next = fresh();
    expect(await replace(next, previous: peer.config), isFalse);
    expect(next.input.hasListener, isFalse);
    final direct = CoreConfig(baseUrl: 'https://direct.example.test', token: 'mock-direct');
    app.config = direct;
    app.stage = AppStage.ready;
    expect(await replace(peer), isFalse);
    expect(peer.opens, isEmpty);
    expect(peer.input.hasListener, isFalse);
    expect(app.config!.token, direct.token);
  });

  for (final failure in ['401', 'disabled', 'other', 'unexpected', 'stale', 'dismissed']) {
    test('failed handoff preserves healthy channel: $failure', () async {
      expect(await app.openConnect(peer.config), isTrue);
      await pumpEventQueue();
      final original = app.config;
      final api = app.api;
      final next = fresh();
      if (failure == '401') next.status = 401;
      if (failure == 'disabled') next.active = false;
      if (failure == 'other') next.id = 'other';
      var active = true;
      final pending = replace(
        next,
        previous: failure == 'stale' ? peer.config : null,
        id: failure == 'unexpected' ? 'other' : 'verified',
        current: () => active,
      );
      if (failure == 'dismissed') active = false;
      expect(await pending, isFalse);
      expect(next.opens, ['unexpected', 'stale'].contains(failure) ? <String>[] : ['/api/me']);
      expect(next.input.hasListener, isFalse);
      expect(app.config, same(original));
      expect(app.api, same(api));
      expect(app.stage, AppStage.ready);
      expect((await api.me()).id, 'verified');
      expect(peer.input.hasListener, isTrue);
    });
  }

  for (final action in ['cancel', 'sign out', 'supersede']) {
    test('$action during verification closes only the losing clients', () async {
      expect(await app.openConnect(peer.config), isTrue);
      final slow = fresh()..hold = true;
      final pending = replace(slow);
      await pumpEventQueue();
      expect(slow.opens, ['/api/me']);
      expect(peer.input.hasListener, isTrue);
      await expectLater(replace(slow), throwsStateError);
      await expectLater(replace(peer), throwsStateError);
      if (action == 'cancel') {
        app.cancelConnect();
        expect(app.config!.connectClient, same(peer.config.connectClient));
        expect(peer.input.hasListener, isTrue);
      } else if (action == 'sign out') {
        await app.signOut();
        expect(app.hasSession, isFalse);
        expect(peer.input.hasListener, isFalse);
      } else {
        final winner = fresh();
        expect(await replace(winner), isTrue);
        expect(app.config!.connectClient, same(winner.config.connectClient));
        expect(winner.input.hasListener, isTrue);
        expect(peer.input.hasListener, isFalse);
      }
      expect(await pending, isFalse);
      expect(slow.input.hasListener, isFalse);
    });
  }

  test('change server drops only the protected session', () async {
    expect(await app.openConnect(peer.config), isTrue);
    await app.changeServer();
    expect(app.config, isNull);
    expect(app.stage, AppStage.connect);
    expect(peer.input.hasListener, isFalse);
  });

  test('active client is closed on dispose', () async {
    final other = AppSession();
    expect(await other.openConnect(peer.config), isTrue);
    other.dispose();
    expect(peer.input.hasListener, isFalse);
  });

  test('dispose stops the route owner and both channels during handoff', () async {
    final other = AppSession();
    expect(await other.openConnect(peer.config), isTrue);
    final next = fresh()..hold = true;
    var stops = 0;
    other.onConnectDispose = () => stops++;
    final pending = other.replaceConnect(
      next.config,
      previous: other.config!,
      expectedAccount: 'verified',
      current: () => true,
    );
    await pumpEventQueue();
    other.dispose();
    expect(await pending, isFalse);
    expect(stops, 1);
    expect(other.onConnectDispose, isNull);
    expect(next.input.hasListener, isFalse);
    expect(peer.input.hasListener, isFalse);
  });

  test('dispose cancels pending login', () async {
    final other = AppSession();
    final pending = other.openConnect(peer.config);
    other.dispose();
    expect(await pending, isFalse);
    expect(peer.input.hasListener, isFalse);
  });
  test('reserved origin cannot be used for direct login or bypass verification', () async {
    final direct = CoreConfig(baseUrl: CoreConfig.connectOrigin.origin);
    await expectLater(app.connect(direct.baseUrl, () => true), throwsArgumentError);
    await expectLater(app.open(direct), throwsArgumentError);
    await expectLater(app.openConnect(direct), throwsArgumentError);
    expect(() => app.config = peer.config, throwsArgumentError);
    peer.config.connectClient!.close();
  });
}
