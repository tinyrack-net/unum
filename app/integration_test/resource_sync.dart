import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unum_app/src/session.dart';

/// Use independent transports: no local mutation callbacks or route changes.
Future<void> checkResourceSync(WidgetTester tester, AppSession session, String base, String token) async {
  Future<void> until(bool Function() condition) async {
    for (var n = 0; n < 100 && !condition(); n++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(condition(), isTrue, reason: 'sidebar did not converge');
  }

  final headers = {'authorization': 'Bearer $token', 'content-type': 'application/json'};
  await _withProjectEnvironment(tester, session, base, (name) async {
    await until(() => session.activity.resources.caughtUp);
    final project = await http.post(
      Uri.parse('$base/api/projects'),
      headers: headers,
      body: jsonEncode({'name': 'Remote', 'env': name, 'path': '/project'}),
    );
    expect(project.statusCode, 200);
    final id = jsonDecode(project.body)['id'] as String;
    await until(() => session.project(id)?.name == 'Remote');
    // Only expanded project windows participate in automatic sidebar sync.
    await session.expandProject(id);
    final url = Uri.parse('$base/api/projects/$id');
    session.activity.connect(null);
    final rename = await http.put(url, headers: headers, body: jsonEncode({'name': 'Recovered'}));
    expect(rename.statusCode, 200);
    final ws = await WebSocket.connect('${base.replaceFirst('http', 'ws')}/ws?token=$token');
    try {
      ws.add(jsonEncode({'type': 'open', 'id': null, 'project': id}));
      ws.add(jsonEncode({'type': 'user_message', 'text': 'Sync fixture @say ok'}));
      await ws
          .firstWhere((msg) => jsonDecode(msg)['type'] == 'turn_done')
          .timeout(const Duration(seconds: 15));
    } finally {
      await ws.close();
    }
    bool hasChat() => session.conversations!.any((c) => c.project == id);
    expect(hasChat(), isFalse);
    session.activity.connect(session.api);
    await until(() => session.project(id)?.name == 'Recovered' && hasChat());
    expect((await http.delete(url, headers: headers)).statusCode, 204);
    await until(() => session.project(id) == null && !hasChat());
  });
  final changes = session.activity.resources.changes;
  var notesChanged = false;
  void changed() => notesChanged |= changes.value.contains('notes');
  changes.addListener(changed);
  try {
    final response = await http.post(
      Uri.parse('$base/api/notes'),
      headers: headers,
      body: jsonEncode({'title': 'Remote note', 'content': 'Sync fixture'}),
    );
    expect(response.statusCode, 200);
    await until(() => notesChanged);
  } finally {
    changes.removeListener(changed);
  }
  await tester.pumpAndSettle();
  // Visible to the native runners even if a subsequent device test fails.
  const success =
      'ok   resource sync: remote create, offline rename and chat, cascade delete, note notification';
  if (Platform.isAndroid) {
    debugPrint(success);
  } else {
    stdout.writeln(success);
  }
}

Future<void> _withProjectEnvironment(
  WidgetTester tester,
  AppSession session,
  String base,
  Future<void> Function(String name) run,
) async {
  // A fresh account has no environments. Pair a test-only folder responder
  // without granting the test server shell access to the phone or desktop.
  const name = 'sync-fixture';
  final created = await session.api.createEnv(name: name);
  try {
    final socket = await WebSocket.connect(
      '${base.replaceFirst('http', 'ws')}/envd/connect?name=$name',
      headers: {'Authorization': 'Bearer ${created.pairingToken}'},
    );
    try {
      socket.add(
        jsonEncode({
          'type': 'hello',
          'protocol_version': 1,
          'env_name': name,
          'os': 'linux',
          'hostname': name,
          'envd_version': 'test',
        }),
      );
      socket.listen((frame) {
        final request = jsonDecode(frame as String) as Map;
        final value = switch (request['op']['op']) {
          'stat' => {'kind': 'stat', 'name': 'project', 'is_dir': true, 'size': 0},
          'list_dir' => {'kind': 'dir', 'entries': []},
          _ => null,
        };
        socket.add(
          jsonEncode({
            'type': 'response',
            'id': request['id'],
            'result': value == null
                ? {'status': 'err', 'message': 'Not found'}
                : {'status': 'ok', 'value': value},
          }),
        );
      });
      for (var n = 0; n < 100; n++) {
        final env = (await session.api.envs()).singleWhere((e) => e.name == name);
        if (env.state == 'connected') break;
        if (n == 99) fail('Test environment did not connect');
        await tester.pump(const Duration(milliseconds: 100));
      }
      await run(name);
    } finally {
      await socket.close();
    }
  } finally {
    await session.api.deleteEnv(name);
  }
}
