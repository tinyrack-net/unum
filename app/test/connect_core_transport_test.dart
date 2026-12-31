import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:unum_app/src/core_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = '11111111-1111-4111-8111-111111111111';
  late StreamController<ConnectStreamFrame> input;
  late List<Object?> opens;
  late CoreConfig config;
  late CoreApi api;
  void reply(int id, ConnectStreamKind kind, [String data = '']) =>
      input.add(ConnectStreamFrame(id: id, kind: kind, payload: utf8.encode(data)));

  setUp(() {
    input = StreamController();
    opens = [];
    config = CoreConfig.connect(
      ConnectReadClient(
        origin: CoreConfig.connectOrigin,
        frames: input.stream,
        sendFrame: (frame) async {
          if (frame.kind != ConnectStreamKind.open) return;
          final open = jsonDecode(utf8.decode(frame.payload)) as Map;
          opens.add(open);
          if (open.containsKey('socket')) {
            reply(frame.id, ConnectStreamKind.response, '{"status":101}');
            if (open['socket'] == '/api/events?sparse=true') {
              reply(frame.id, ConnectStreamKind.text, '{"type":"snapshot","activities":[]}');
            }
            return;
          }
          reply(frame.id, ConnectStreamKind.response, '{"status":200}');
          reply(frame.id, ConnectStreamKind.data, switch (open['path']) {
            '/api/me' =>
              '{"id":"a","email":"a@example.test","display_name":"A","role":"user","status":"active"}',
            '/api/conversations' => '[]',
            '/api/conversations/page?limit=50&cursor=next' => '{"items":[]}',
            _ => 'abc',
          });
          reply(frame.id, ConnectStreamKind.finish);
        },
      ),
    );
    api = CoreApi(config);
  });
  tearDown(() async {
    config.connectClient!.close();
    await input.close();
  });

  test('authenticated reads, range and streamed thumbnail use only origin-form metadata', () async {
    await expectLater(api.status(), throwsA(isA<ApiException>()));
    expect((await api.me()).id, 'a');
    expect(await api.conversations(), isEmpty);
    expect((await api.conversationPage(cursor: 'next')).items, isEmpty);
    expect((await api.fileRange(attachment: id, end: 2)).body, 'abc');
    expect(await api.attachmentThumbnail(id), isNull);
    expect(opens, [
      {'path': '/api/status'},
      {'path': '/api/me'},
      {'path': '/api/conversations'},
      {'path': '/api/conversations/page?limit=50&cursor=next'},
      {'path': '/api/attachments/$id', 'range': 'bytes=0-2'},
      {'path': '/api/attachments/$id/thumbnail'},
    ]);
  });

  test('no alternate transport, credentials, public routes, unrelated writes or device sockets', () async {
    final direct = MockClient((_) async => fail('unexpected direct HTTP'));
    expect(() => CoreApi(config, client: direct), throwsArgumentError);
    expect(
      () => CoreApi(const CoreConfig(baseUrl: 'https://other.test'), client: config.connectClient),
      throwsArgumentError,
    );
    expect(() => config.withToken('mock'), throwsStateError);
    expect(() => config.ws('/devices/ws'), throwsStateError);
    expect(() => api.directBrowserSocket('profile'), throwsStateError);
    expect(() => config.http('/api/devices/../me'), throwsStateError);
    expect(() => config.http('https://other.test/api/me'), throwsStateError);
    await expectLater(api.devices(), throwsA(isA<ApiException>()));
    await expectLater(api.logout(), throwsA(isA<ApiException>()));
    await expectLater(api.discardAttachment('$id/thumbnail'), throwsA(isA<ApiException>()));
    await expectLater(api.conversationPage(cursor: 'a&token=mock'), throwsA(isA<ApiException>()));
    expect(opens, isEmpty);
  });

  test('chat and activity share the authenticated stream without direct URL or token', () async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
      (_) async => null,
    );
    final chat = ChatConnection(config);
    await chat.connect();
    final store = ActivityStore()..connect(api);
    await pumpEventQueue();
    expect(store.hasSnapshot, isTrue);
    expect(opens, [
      {'socket': '/ws?compact_runs=true&paged_items=true&lazy_tools=true&bounded_items=true'},
      {'socket': '/api/events?sparse=true'},
    ]);
    store.dispose();
    await chat.close();
    await pumpEventQueue();
    expect(await api.conversations(), isEmpty);
  });
}
