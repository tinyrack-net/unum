// Phone app on the dedicated emulator (unum_test) against a test stack:
// Settings → This device turns location on, the device comes online, and the
// assistant gets the emulator's GPS fix through device_location.
//
//   scripts/android-test.sh <base-url>
//
// The emulator reaches the WSL host stack at 10.0.2.2 (adb reverse is not
// needed). The runner sets the fix with `adb emu geo fix 126.978 37.5665`.
import 'dart:convert';
import 'dart:io';

import 'package:unum_app/main.dart';
import 'package:unum_app/src/device/feature.dart';
import 'package:unum_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:flutter/widgets.dart' show Scrollable;
import 'package:tinyrack_ui/tinyrack_ui.dart' show TRNavigationPane, TRSwitch;
import 'package:shared_preferences/shared_preferences.dart';

import 'resource_sync.dart';
import 'pod_native.dart';

import '../test/support/decision_layout.dart';

const base = String.fromEnvironment('UNUM_TEST_BASE');

Future<void> _until(WidgetTester t, bool Function() ok, {int seconds = 20}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (ok()) return;
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  decisionLayoutTests();

  testWidgets('location: on in This device, the assistant gets the fix', (t) async {
    expect(base, isNotEmpty);
    final status = jsonDecode((await http.get(Uri.parse('$base/api/status'))).body) as Map<String, dynamic>;
    final defaults = status['llm_defaults'] as Map<String, dynamic>;
    final setup = await http.post(
      Uri.parse('$base/api/setup'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'setup_code': 'DEV-SETUP',
        'password': '00000000',
        'device_name': 'Test Phone',
        'use_server_key': true,
        'provider': {
          'name': 'Server',
          'preset': 'bifrost',
          'base_url': defaults['base_url'],
          'model': defaults['model'],
        },
      }),
    );
    final token = (jsonDecode(setup.body) as Map<String, dynamic>)['token'] as String;
    await checkNativePod(t, base, token);
    SharedPreferences.setMockInitialValues({'core.url': base, 'core.token': token});

    final session = AppSession();
    await t.pumpWidget(UnumApp(session: session..boot()));
    await _until(t, () => session.stage == AppStage.ready);
    await _until(t, () => session.device.link.online);
    expect(session.device.link.online, isTrue);

    await checkResourceSync(t, session, base, token);
    // Phone layout: Settings is in the drawer.
    await t.tap(find.bySemanticsLabel('Open navigation'));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel('Settings'));
    await t.pumpAndSettle();
    // Comfortable rows put the category below the fold on a phone.
    await t.scrollUntilVisible(
      find.text('This device'),
      240,
      scrollable: find.descendant(of: find.byType(TRNavigationPane), matching: find.byType(Scrollable)).first,
    );
    await t.pumpAndSettle();
    await t.tap(find.text('This device'));
    await t.pumpAndSettle();
    expect(find.text('Location'), findsOneWidget);

    // Permission is granted by the runner (pm grant), so turning it on does
    // not wait on the system dialog.
    final location = session.device.link.features.firstWhere((f) => f.id == 'location');
    expect(session.device.link.supported(location), isTrue, reason: 'location services on in the emulator');
    final toggle = find.byWidgetPredicate((w) => w is TRSwitch && w.semanticLabel == 'Location');
    await t.ensureVisible(toggle);
    await t.pumpAndSettle();
    await t.tap(toggle);
    await _until(t, () => session.device.link.enabled(location));
    expect(session.device.link.enabled(location), isTrue);

    final ws = await WebSocket.connect('${base.replaceFirst('http', 'ws')}/ws?token=$token');
    ws.add(jsonEncode({'type': 'open', 'id': null}));
    ws.add(
      jsonEncode({
        'type': 'user_message',
        'text': '@call device_location {"device": "Test Phone", "precise": true} @say {{last}}',
      }),
    );
    final text = StringBuffer();
    final pending = ws.listen((m) {
      final ev = jsonDecode(m as String) as Map<String, dynamic>;
      if (ev['type'] == 'assistant_delta') text.write(ev['text']);
      if (ev['type'] == 'turn_done') text.write('<done>');
    });
    // The device answers from this app, so keep pumping while waiting.
    await _until(t, () => text.toString().contains('<done>'), seconds: 60);
    await pending.cancel();
    await ws.close();
    final out = text.toString();
    expect(out, contains('"latitude":37.56'), reason: out);
    expect(out, contains('"longitude":126.97'), reason: out);

    // Off: the tool disappears for the assistant.
    await t.tap(toggle);
    await _until(t, () => !session.device.link.enabled(location));
    expect(location, isA<PlatformFeature>());
  });
}
