import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/device/device_link.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/device/wsl_discovery.dart';
import 'package:unum_app/src/local_scope.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings.dart';
import 'package:unum_app/src/l10n/localization.dart';

class _MissingIdentity extends DemoBackend {
  _MissingIdentity() : super('chat.new', const {});
  final paths = <String>[];
  bool mismatch = false;
  @override
  http.Client get client => _client;
  late final _client = MockClient((request) async {
    paths.add(request.url.path);
    return http.Response('{}', mismatch ? 200 : 404);
  });
}

class _Computer extends ThisComputer {
  Completer<void>? draining;
  int stops = 0;

  @override
  Future<void> signedOut() async {
    stops++;
    final pending = draining;
    await super.signedOut();
    await pending?.future;
  }
}

class _Devices extends Fake implements DeviceFeatures {
  @override
  final _Computer computer = _Computer();
  @override
  final link = DeviceLink([]);
}

class _Session extends AppSession {
  _Session() : super.demo();
  final _devices = _Devices();
  @override
  _Devices get device => _devices;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('protocol mismatch asks for an update instead of polling the server', () async {
    final backend = _MissingIdentity()..mismatch = true;
    final session = AppSession.demo();
    addTearDown(session.dispose);
    await session.open(CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend));
    expect(backend.paths, ['/api/status']);
    expect(session.error, currentMessages.coreProtocolMismatch);
    expect(session.stage, AppStage.connect);
    expect(session.recovery.active, isFalse);
    expect(session.hasSession, isFalse);
    expect(session.config, isNull);
  });

  test('live mismatch detaches local sharing and joins cleanup before reopening', () async {
    final backend = DemoBackend('chat.new', const {});
    final login = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
    await SettingsStore().save(login);
    final prefs = await SharedPreferences.getInstance();
    final key = 'device.this_computer.v2.${localScope(login, accountId: 'demo')}';
    // No native token: even a bundled build cannot start a process.
    await prefs.setString(key, jsonEncode({'enabled': true, 'env': 'test'}));
    await prefs.setString('$key.wsl.guest', jsonEncode({'enabled': true, 'token': 'mock'}));
    final saved = {for (final key in prefs.getKeys()) key: prefs.get(key)};
    final session = _Session();
    addTearDown(session.dispose);
    final computer = session.device.computer;
    await computer.init();
    await session.open(login);
    await session.refreshConversations();
    expect(session.stage, AppStage.ready);
    expect(computer.enabled, isTrue);
    expect(session.device.link.onOffline, isNotNull);
    computer.distributions = [const WslDistribution('guest', 'Test', 2)];
    computer.discoveryError = 'old';
    final stopping = computer.draining = Completer<void>();
    var retries = 0;
    session.recovery.socketStatus(() => retries++, offline: true);
    backend.status['protocol_version'] = appProtocolVersion + 1;
    session.checkConnection();
    await pumpEventQueue();
    expect(session.stage, AppStage.connect);
    expect(session.error, currentMessages.coreProtocolMismatch);
    expect(session.hasSession, isFalse);
    expect(session.config, isNull);
    expect(session.status, isNull);
    expect(session.accountId, isNull);
    expect(session.conversations, isNull);
    expect(session.projects, isNull);
    expect(session.device.link.onOffline, isNull);
    expect(computer.enabled, isFalse);
    expect(computer.name, isNull);
    expect(computer.needsConsent, isFalse);
    expect(computer.distributions, isEmpty);
    expect(computer.discoveryError, isNull);
    expect(computer.wslEnabled('guest'), isFalse);
    session.checkConnection();
    session.recovery.retryAll();
    expect(session.recovery.active, isFalse);
    expect(session.recovery.interrupted, isFalse);
    expect(retries, 0);
    expect({for (final key in prefs.getKeys()) key: prefs.get(key)}, saved);
    backend.status['protocol_version'] = appProtocolVersion;
    final reopening = session.open(login);
    await pumpEventQueue();
    expect(computer.stops, 2);
    expect(computer.enabled, isFalse);
    stopping.completeError(StateError('late stop failure'));
    await reopening;
    expect(session.stage, AppStage.ready);
    expect(computer.enabled, isTrue);
    expect(computer.wslEnabled('guest'), isTrue);
  });

  test('a missing identity cannot be authenticated by a project listing', () async {
    final backend = _MissingIdentity();
    final session = AppSession.demo();
    addTearDown(session.dispose);
    await session.open(
      CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend),
      verified: ServerStatus.fromJson(backend.status),
    );
    expect(backend.paths, ['/api/me']);
    expect(session.stage, AppStage.unreachable);
    expect(session.accountId, isNull);
    expect(session.hasSession, isTrue);
  });

  test('demo serves paged global and scoped chats and keeps a separate main row', () async {
    final session = DemoSession('chat.main', '/', AppStage.ready);
    addTearDown(session.dispose);
    final api = session.api;
    expect((await api.status()).configured, isTrue);
    expect((await api.me()).status, AccountStatus.active);
    final backend = session.backend;
    backend.projects.add({'id': 'p', 'name': 'P', 'env': 'local', 'path': '/p'});
    backend.summaries.add(backend.summary('scoped', 'Scoped')..['project'] = 'p');
    for (var i = 0; i < 50; i++) {
      backend.summaries.add(backend.summary('row-$i', 'Row $i'));
    }
    final first = await api.conversationPage();
    expect(first.main?.id, 'main');
    expect(first.items, hasLength(50));
    expect(first.nextCursor, isNotNull);
    final last = await api.conversationPage(cursor: first.nextCursor);
    expect(last.items.single.id, 'row-49');
    expect(last.nextCursor, isNull);
    expect((await api.projectById('p'))?.name, 'P');
    expect(await session.freshProjectCount('p'), 1);
    await session.refreshConversations();
    expect(session.conversationError, isNull);
    expect(session.conversations!.any((c) => c.project != null), isFalse);
    await session.expandProject('p');
    expect(session.conversations!.where((c) => c.project == 'p').single.id, 'scoped');
  });

  test('a demo send preserves project and result sequence on reopen', () async {
    final session = DemoSession('chat.activity', '/', AppStage.ready);
    addTearDown(session.dispose);
    final socket = session.backend.chat(session.config!, null);
    addTearDown(socket.close);
    socket.open(null, project: 'workspace', requestId: 1);
    final done = socket.events.where((e) => e is TurnDone).cast<TurnDone>().first;
    socket.send('hello');
    expect((await done).resultSeq, 1);
    final page = await session.api.conversationPage(project: 'workspace');
    final id = page.items.first.id;
    expect(page.items.first.title, 'hello');
    final opened = socket.events.where((e) => e is Opened).cast<Opened>().first;
    socket.open(id, requestId: 2);
    expect((await opened).resultSeq, 1);
  });
}
