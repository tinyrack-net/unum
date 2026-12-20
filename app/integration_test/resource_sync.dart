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
  final envs = jsonDecode((await http.get(Uri.parse('$base/api/envs'), headers: headers)).body) as List;
  final env = envs.firstWhere((e) => e['name'] == 'sandbox-1');
  await until(() => session.activity.resources.caughtUp);
  final project = await http.post(
    Uri.parse('$base/api/projects'),
    headers: headers,
    body: jsonEncode({'name': 'Remote', 'env': env['name'], 'path': '/workspace'}),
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
    await ws.firstWhere((msg) => jsonDecode(msg)['type'] == 'turn_done').timeout(const Duration(seconds: 15));
  } finally {
    await ws.close();
  }
  bool hasChat() => session.conversations!.any((c) => c.project == id);
  expect(hasChat(), isFalse);
  session.activity.connect(session.api);
  await until(() => session.project(id)?.name == 'Recovered' && hasChat());
  expect((await http.delete(url, headers: headers)).statusCode, 204);
  await until(() => session.project(id) == null && !hasChat());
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
