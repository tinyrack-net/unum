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
import 'package:flutter/widgets.dart' show EditableText, Scrollable, ValueKey, debugPrint;
import 'package:tinyrack_ui/tinyrack_ui.dart' show TRChatComposer, TRIconButton, TRNavigationPane, TRSwitch;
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
        'email': 'admin@example.test',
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
    await _backgroundPills(t);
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

// Drive the real composer and socket against the isolated scripted mock. Do
// not register TestTextInput: the inset check must come from Android's IME.
Future<void> _backgroundPills(WidgetTester t) async {
  final composer = find.byType(TRChatComposer);
  final field = find.descendant(of: composer, matching: find.byType(EditableText));
  final queue = find.byKey(const ValueKey('queue-pill'));
  final agents = find.byKey(const ValueKey('agents-pill'));
  Finder action(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);
  final stop = action('Stop');
  final workers = find.bySemanticsLabel('Subagents · 2 active');
  final followUp = find.text('Summarize findings');
  final stopAll = action('Stop all agents');

  Future<void> visible(Finder f) async {
    await _until(t, () => f.hitTestable().evaluate().isNotEmpty, seconds: 8);
    expect(f.hitTestable(), findsOneWidget);
  }

  Future<void> send(String text, String label) async {
    await visible(field);
    t.widget<EditableText>(field).controller.text = text;
    await t.pump();
    await visible(action(label));
    await t.tap(action(label));
    await t.pump();
  }

  Future<void> capture(String state) async {
    await t.pump(const Duration(milliseconds: 400));
    debugPrint('android pills: $state');
    // Leave a frame on screen for the host's adb screencap poll.
    await t.pump(const Duration(seconds: 2));
  }

  final args = jsonEncode({
    'tasks': [
      for (final title in ['Audit layout', 'Verify colors']) {'title': title, 'task': '@slow 1 Checking*90'},
    ],
  });
  await send('@call subagent_spawn $args\n@slow 0.8 Reviewing updates*100', 'Send');
  final approve = find.text('Allow once');
  await _until(t, () => agents.evaluate().isNotEmpty || approve.evaluate().isNotEmpty, seconds: 8);
  if (approve.evaluate().isNotEmpty) await t.tap(approve);
  await visible(agents);
  expect(workers, findsOneWidget);
  await send('Summarize findings', 'Add to queue');
  await send('Compare revisions', 'Add to queue');
  await visible(queue);
  await visible(stop);
  expect(t.getRect(queue).right, lessThan(t.getRect(agents).left));
  await capture('foreground');
  await t.tap(queue);
  await visible(followUp);
  await visible(find.text('Compare revisions'));
  await capture('queue');
  await t.tap(agents);
  await visible(stopAll);
  expect(followUp, findsNothing);
  await visible(field);
  await t.tap(field);
  await _until(t, () => t.view.viewInsets.bottom > 0, seconds: 8);
  await capture('keyboard');
  expect(t.view.viewInsets.bottom, isPositive);
  expect(
    t.getRect(composer).bottom,
    lessThanOrEqualTo((t.view.physicalSize.height - t.view.viewInsets.bottom) / t.view.devicePixelRatio + 1),
  );
  expect(stopAll.hitTestable(), findsOneWidget);
  await visible(stop);
  await t.tap(stop);
  await _until(t, () => stop.evaluate().isEmpty, seconds: 8);
  expect(stop, findsNothing);
  expect(workers, findsOneWidget);
  await t.tap(queue);
  await visible(find.text('Send queued messages'));
  expect(stopAll, findsNothing);
  expect(followUp.hitTestable(), findsOneWidget);
  await capture('stopped');
  await t.tap(queue);
  t.widget<EditableText>(field).focusNode.unfocus();
  await _until(t, () => t.view.viewInsets.bottom == 0);
  debugPrint('android pills: passed');
}
