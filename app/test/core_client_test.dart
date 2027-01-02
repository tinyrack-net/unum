import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('credential metadata requires origins arrays, even for a single site', () {
    const item = {
      'id': 'one',
      'name': 'Service',
      'title': 'Service',
      'kind': 'login',
      'origin': 'https://a.test',
      'fields': [],
      'updated_at': 7,
    };
    expect(() => SecretInfo.fromJson(item), throwsFormatException);
    expect(() => CapsuleCredential.fromJson(item), throwsFormatException);
    expect(
      () => BrowserProfile.fromJson({
        ...item,
        'description': '',
        'logins': [item],
      }),
      throwsFormatException,
    );
    expect(
      () => AgentRequest.fromJson({...item, 'kind': 'credential', 'secret_kind': 'login', 'sign_in': true}),
      throwsFormatException,
    );
  });
  test('Vault hint order, empty hints and metadata-only PUT', () async {
    const singleSite = {
      'id': 'old',
      'kind': 'api_token',
      'name': 'Service',
      'origins': ['https://a.test'],
      'fields': ['token'],
      'updated_at': 7,
    };
    final old = SecretInfo.fromJson(singleSite);
    final generic = SecretInfo.fromJson({...singleSite, 'id': 'empty', 'origins': [], 'last_used_at': 9});
    final multi = SecretInfo.fromJson({
      ...singleSite,
      'id': 'multi',
      'origins': ['https://b.test', 'https://c.test'],
    });
    expect(old.origins, ['https://a.test']);
    expect(generic.origins, isEmpty);
    expect(vaultChoices([old, generic, multi], origins: ['https://c.test']), [multi, generic, old]);
    final slot = CapsuleCredential.fromJson({
      'kind': 'api_token',
      'title': 'Application',
      'fields': ['key'],
      'origins': ['https://a.test'],
    });
    expect(slot.choices([old, multi]), isEmpty);
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        expect(request.method, 'PUT');
        expect(request.url.path, '/api/vault/secrets/old');
        expect(request.url.queryParameters['expected_updated_at'], '7');
        expect(jsonDecode(request.body), {
          'kind': 'api_token',
          'name': 'Service',
          'origins': multi.origins,
          'fields': {},
        });
        return http.Response(jsonEncode({...singleSite, 'origins': multi.origins}), 200);
      }),
    );
    expect((await api.updateSecret(old, name: old.name, origins: multi.origins)).origins, multi.origins);
  });
  test('coded 401 cannot expire a login or signal successful transport recovery', () async {
    var successes = 0;
    final failures = <ApiException>[];
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      onFailure: failures.add,
      onSuccess: () => successes++,
      client: MockClient(
        (_) async => http.Response('{"error":"session expired; sign in again","code":"provider_auth"}', 401),
      ),
    );
    await expectLater(api.me(), throwsA(isA<ApiException>().having((e) => e.expired, 'expired', false)));
    expect(successes, 0);
    expect(failures, isEmpty);
  });

  test('pairing sends only a name and optional WSL origin', () async {
    const origin = WslOrigin('studio', 'Ubuntu', 2);
    for (final wsl in [null, origin]) {
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
        client: MockClient((request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/api/envs');
          expect(jsonDecode(request.body), {'name': 'work', if (wsl != null) 'wsl': wsl.toJson()});
          return http.Response('{"env":{"name":"work","state":"disconnected"},"pairing_token":"demo"}', 200);
        }),
      );
      final paired = await api.createEnv(name: 'work', wsl: wsl);
      expect(paired.env.name, 'work');
      expect(paired.pairingToken, 'demo');
    }
  });

  test('Vault excludes legacy browser storage', () async {
    final calls = <String>[];
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer test');
        calls.add('${request.method} ${request.url.path}');
        if (request.method == 'GET') {
          return http.Response(
            '[{"kind":"browser_state"},'
            '{"kind":"login","id":"a","origins":["https://example.test"],"name":"Work","fields":[],"updated_at":1}]',
            200,
          );
        }
        return http.Response('', 204);
      }),
    );
    expect((await api.secrets()).single.name, 'Work');
    expect(calls, ['GET /api/vault/secrets']);
  });

  test('browser reset targets one encoded profile with an explicit unlink flag and accepts 204', () async {
    for (final unlink in [false, true]) {
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://example.test/prefix', token: 'test'),
        client: MockClient((request) async {
          expect(request.headers['authorization'], 'Bearer test');
          expect(request.method, 'POST');
          expect(request.url.path, '/prefix/api/browser/profiles/a%2Fb/reset');
          expect(jsonDecode(request.body), {'unlink': unlink});
          return http.Response('', 204);
        }),
      );
      await api.resetBrowserProfile('a/b', unlink: unlink);
    }
  });

  test('only interrupt sends add the interrupt flag to queue_add', () {
    final queued = const QueuedMessage('m', 'next').toJson();
    expect(queued, {'type': 'queue_add', 'id': 'm', 'text': 'next', 'steer': false, 'attachments': []});
    expect(QueuedMessage.fromJson(queued).interrupt, isFalse);
    final interrupt = const QueuedMessage('m', 'next', interrupt: true).toJson();
    expect(interrupt, {...queued, 'interrupt': true});
    expect(QueuedMessage.fromJson(interrupt).interrupt, isTrue);
  });

  test('queued drafts carry file IDs, snapshots and promotions carry full attachments', () {
    final file = {'id': 'file', 'name': 'notes.md', 'size': 10, 'mime': 'text/markdown'};
    final entry = {
      'id': 'm',
      'text': '',
      'attachments': [file],
      'steer': true,
    };
    final snapshot = CoreEvent.fromJson({
      'type': 'queue_changed',
      'revision': 4,
      'paused': true,
      'pending': [entry],
    }) as QueueChanged;
    expect(snapshot.paused, isTrue);
    expect(snapshot.pending.single.toJson(), {
      ...entry,
      'type': 'queue_add',
      'attachments': ['file'],
    });
    final reused = QueuedMessage.fromJson({
      ...entry,
      'attachment_refs': ['file'],
    });
    expect(reused.toJson()['attachment_refs'], ['file']);
    expect(QueueChange(snapshot.revision, QueueAction.move, id: 'm', index: 0).toJson(), {
      'type': 'queue_change',
      'revision': 4,
      'action': 'move',
      'id': 'm',
      'index': 0,
    });
    expect((CoreEvent.fromJson({'type': 'queue_editing', 'id': 'm'}) as QueueEditing).id, 'm');
    expect(const QueueChange(4, QueueAction.cancelEdit, id: 'm').toJson()['action'], 'cancel_edit');
    final applied = CoreEvent.fromJson({
      'type': 'queue_applied',
      'id': 'm',
      'steer': true,
      'item': {...entry, 'type': 'user'},
    }) as QueueApplied;
    expect(applied.item.attachments.single.name, 'notes.md');
    expect(applied.steer, isTrue);
    expect(CoreEvent.fromJson({'type': 'queue_ack', 'id': 'm'}), isA<QueueAck>());
    expect(CoreEvent.fromJson({'type': 'queue_error', 'message': 'conflict'}), isA<QueueError>());
  });
  test('device wire format and authenticated queue acknowledgement', () async {
    expect(DeviceUpdateWire.requestUpdate, 'request_update');
    expect(DeviceUpdateWire.updateState('checking'), {'type': 'update_state', 'update_state': 'checking'});
    var ok = true;
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer test');
        if (request.method == 'GET') {
          expect(request.url.path, '/api/devices');
          return http.Response(
            '[{"id":"link","session":"session","name":"Studio","app_version":"1.2.3","update_state":"idle"},{"id":"old","session":"other","name":"Web"}]',
            200,
          );
        }
        expect(request.method, 'POST');
        expect(request.url.path, '/api/devices/link/update');
        expect(request.body, isEmpty);
        return http.Response('{"ok":$ok}', 200);
      }),
    );
    final devices = await api.devices();
    expect(devices.first.session, 'session');
    expect(devices.first.appVersion, '1.2.3');
    expect(devices.first.updateState, 'idle');
    expect(devices.last.updateState, isNull);
    await api.requestDeviceUpdate(devices.first.id);
    ok = false;
    await expectLater(api.requestDeviceUpdate(devices.first.id), throwsA(isA<ApiException>()));
  });

  test('a conversation keeps the model of its last message', () {
    final items = <TranscriptItem>[
      TranscriptItem.fromJson({'type': 'user', 'text': 'legacy'}),
    ];
    expect(ModelSelection.restore(items), isNull);
    items.add(
      TranscriptItem.fromJson({
        'type': 'user',
        'text': 'first',
        // Older servers also sent whether the route followed the default.
        'route': {'provider': 'p', 'model': 'm', 'pinned': false},
      }),
    );
    items.add(const AssistantItem('response'));
    expect(ModelSelection.restore(items)?.toJson(), {'mode': 'pinned', 'provider': 'p', 'model': 'm'});
    items.add(const UserItem('switch', route: TurnModel('q', 'n', contextWindow: 4096)));
    expect(ModelSelection.restore(items)?.toJson(), {
      'mode': 'pinned',
      'provider': 'q',
      'model': 'n',
      'context_window': 4096,
    });
  });
  test('agent-only selections reset the model; transcript routes retain agent and pin', () {
    const id = '60c08998-b3ba-4511-8f47-cfe157eea30e';
    expect(const ModelSelection.agent(id).toJson(), {'mode': 'agent', 'agent_id': id});
    final item = TranscriptItem.fromJson({
      'type': 'user',
      'text': 'hello',
      'route': {'provider': 'p', 'model': 'm', 'agent_id': id, 'context_window': 4096},
    });
    expect(ModelSelection.restore([item, const AssistantItem('ok')])?.toJson(), {
      'mode': 'pinned',
      'provider': 'p',
      'model': 'm',
      'agent_id': id,
      'context_window': 4096,
    });
  });
  test('response usage matches stored replies and metadata-only stream frames', () {
    final data = {
      'usage_total': {
        'responses': 3,
        'input': 492,
        'output': 180,
        'paired_input': 300,
        'paired_read': 122,
        'partial': true,
        'cache_read': 122,
        'reasoning': 20,
      },
      'usage_calls': [
        {'model': 'm', 'input': 100, 'output': 21, 'cache_read': 0, 'reasoning': 7},
      ],
    };
    final item = TranscriptItem.fromJson({'type': 'assistant', 'text': 'hi', ...data}) as AssistantItem;
    final event = CoreEvent.fromJson({'type': 'assistant_delta', 'text': '', ...data}) as AssistantUsage;
    for (final total in [item.usageTotal!, event.usageTotal!]) {
      expect(total.responses, 3);
      expect(total.input, 492);
      expect(total.output, 180);
      expect(total.partial, isTrue);
      expect(total.pairedInput, 300);
      expect(total.pairedRead, 122);
      expect(total.cacheRead, 122);
      expect(total.cacheCreation, isNull);
      expect(total.reasoning, 20);
    }
    for (final call in [item.usageCalls.single, event.usageCalls.single]) {
      expect(call.model, 'm');
      expect(call.input, 100);
      expect(call.output, 21);
      expect(call.cacheRead, 0);
      expect(call.cacheCreation, isNull);
      expect(call.reasoning, 7);
    }
    final old = TranscriptItem.fromJson({'type': 'assistant', 'text': 'old'}) as AssistantItem;
    expect(old.usageCalls, isEmpty);
    expect(old.usageTotal, isNull);
  });
  test('parses core events', () {
    expect(
      CoreEvent.fromJson({'type': 'assistant_delta', 'text': 'hi'}),
      isA<AssistantDelta>().having((e) => e.text, 'text', 'hi'),
    );
    expect(CoreEvent.fromJson({'type': 'assistant_start'}), isA<AssistantStart>());
    expect(
      CoreEvent.fromJson({'type': 'tool_result', 'id': '1', 'ok': true, 'output': 'done'}),
      isA<ToolResultEvent>().having((e) => e.ok, 'ok', true),
    );
    expect(
      CoreEvent.fromJson({'type': 'turn_done'}),
      isA<TurnDone>().having((e) => e.stopped, 'stopped', false),
    );
    expect(
      CoreEvent.fromJson({'type': 'turn_done', 'stopped': true}),
      isA<TurnDone>().having((e) => e.stopped, 'stopped', true),
    );
  });

  test('parses an opened conversation with its transcript', () {
    final e = CoreEvent.fromJson({
      'type': 'opened',
      'id': 'c1',
      'running': true,
      'items': [
        {'type': 'user', 'text': 'hi'},
        {'type': 'assistant', 'text': 'hello'},
        {'type': 'tool', 'id': 't', 'name': 'env_list', 'arguments': {}, 'ok': null, 'output': null},
        {'type': 'error', 'message': 'boom'},
      ],
    });
    expect(e, isA<Opened>().having((o) => o.running, 'running', true));
    final items = (e as Opened).items;
    expect(items.map((i) => i.runtimeType), [UserItem, AssistantItem, ToolItem, ErrorItem]);
    expect((items[2] as ToolItem).ok, isNull);
  });

  test('parses a created conversation', () {
    final e = CoreEvent.fromJson({
      'type': 'created',
      'conversation': {'id': 'c1', 'title': 'Hi', 'created_at': 1, 'updated_at': 2},
    });
    expect(e, isA<Created>().having((c) => c.conversation.title, 'title', 'Hi'));
  });

  test('builds websocket url with token', () {
    const config = CoreConfig(baseUrl: 'https://unum.example/', token: 't');
    expect(config.ws('/ws').toString(), 'wss://unum.example/ws?token=t');
  });

  test('normalizes server addresses', () {
    expect(CoreConfig.normalize(' 192.168.0.10:7000/ '), 'http://192.168.0.10:7000');
    expect(CoreConfig.normalize('https://unum.example'), 'https://unum.example');
  });

  test('parses server status', () {
    final s = ServerStatus.fromJson({
      'name': 'Unum',
      'version': '0.1.0',
      'configured': false,
      'auth': {'mode': 'password'},
      'protocol_version': appProtocolVersion,
      'llm_defaults': {'presets': [], 'base_url': 'https://x/v1', 'model': 'm', 'has_key': true},
    });
    expect(s.configured, isFalse);
    expect(s.llmDefaults.hasKey, isTrue);
  });
}
