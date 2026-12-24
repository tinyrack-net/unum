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
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart' as wire;
import 'package:unum_app/src/collection_viewport.dart';
import 'package:unum_app/src/demo/demo_panel.dart' show Scenario;
import 'package:unum_app/src/demo/options.dart' show DemoFlag;
import 'package:unum_app/src/core_client.dart' show CoreApi, CoreConfig, ChatSetting, SendMode;
import 'package:unum_app/src/device/feature.dart';
import 'package:unum_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:flutter/widgets.dart'
    show EditableText, Navigator, Offset, Scrollable, SizedBox, ValueKey, debugPrint;
import 'package:tinyrack_ui/tinyrack_ui.dart'
    show
        TRChatComposer,
        TRDrawer,
        TRIconButton,
        TRNavigationPane,
        TRSwitch,
        TRScrollArea,
        TRPressTarget,
        TRMotion;
import 'package:shared_preferences/shared_preferences.dart';

import 'resource_sync.dart';
import 'pod_native.dart';

import '../test/support/decision_layout.dart';
import '../test/support/chat_navigation.dart';

const base = String.fromEnvironment('UNUM_TEST_BASE');

Future<void> _until(WidgetTester t, bool Function() ok, {int seconds = 20}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (ok()) return;
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android chat page turns and session restoration', _pageTurns);
  decisionLayoutTests();
  testWidgets('Android Files: lazy grid continues without moving the anchor', (t) async {
    final session = Scenario.find('settings.files.browse')!.withFlags({DemoFlag.many}).create();
    addTearDown(session.dispose);
    await t.pumpWidget(UnumApp(session: session));
    final first = find.text('Report 1.png');
    await _until(t, () => first.evaluate().isNotEmpty);
    expect(first, findsOneWidget);
    final viewport = find.byType(CollectionContinuation).last;
    final scroll = t.widget<CollectionContinuation>(viewport).controller;
    expect(scroll.positions, hasLength(1));
    expect(find.descendant(of: viewport, matching: find.byType(TRScrollArea)), findsOneWidget);
    final position = scroll.position;
    final initial = position.maxScrollExtent;
    await t.drag(viewport, const Offset(0, -320));
    await t.pump(const Duration(milliseconds: 400));
    expect(position.pixels, greaterThan(0));
    expect(find.text('Report 100.png'), findsNothing);
    final target = position.maxScrollExtent - 60;
    position.jumpTo(target);
    await _until(t, () => position.maxScrollExtent > initial * 1.25);
    expect(position.maxScrollExtent, greaterThan(initial * 1.25));
    expect(position.pixels, closeTo(target, 1));
    expect(first, findsNothing);
    await t.pump(const Duration(milliseconds: 160));
    debugPrint('android collections: continued');
    await t.pump(const Duration(seconds: 2));
    await t.scrollUntilVisible(
      find.text('Report 100.png'),
      350,
      scrollable: find.descendant(of: viewport, matching: find.byType(Scrollable)).first,
    );
    await t.pumpAndSettle();
    Finder tile(Finder title) => find.ancestor(of: title, matching: find.byType(TRPressTarget)).first;
    final last = tile(find.text('Report 100.png'));
    await t.ensureVisible(last);
    await t.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    await t.longPress(last);
    await t.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    debugPrint('android collections: selected');
    await t.pump(const Duration(seconds: 2));
    await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Cancel'));
    await t.pumpAndSettle();
    position.jumpTo(0);
    await t.pump(const Duration(milliseconds: 300));
    expect(tile(first).hitTestable(), findsOneWidget);
    debugPrint('android collections: 100 files and scroll restoration passed');
    await t.pumpWidget(const SizedBox.shrink());
  });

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
    // This fixture exercises the follow-up queue, not the default steer action.
    // Seed only the disposable test account before the first composer opens.
    final api = CoreApi(CoreConfig(baseUrl: base, token: token));
    final chat = await api.updateChatSetting(ChatSetting.defaultSendMode, SendMode.followUp.wire);
    expect(chat.defaultSendMode, SendMode.followUp);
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
    // Let the previous stop/send transition finish before tapping in this flow.
    await t.pump(TRMotion.normal);
    await visible(action(label));
    await t.tap(action(label));
    await t.pump();
    await t.pump(TRMotion.normal);
  }

  // Phone panels are modal: dismiss them before interacting with the dock.
  Future<void> dismiss() async {
    final drawer = find.byType(TRDrawer);
    Navigator.of(t.element(drawer)).pop();
    await _until(t, () => drawer.evaluate().isEmpty, seconds: 4);
    expect(drawer, findsNothing);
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
  await dismiss();
  await visible(agents);
  await t.tap(agents);
  await visible(stopAll);
  await capture('agents');
  expect(followUp, findsNothing);
  await dismiss();
  await visible(field);
  await t.tap(field);
  await _until(t, () => t.view.viewInsets.bottom > 0, seconds: 8);
  await visible(agents);
  await capture('keyboard');
  expect(t.view.viewInsets.bottom, isPositive);
  expect(
    t.getRect(composer).bottom,
    lessThanOrEqualTo((t.view.physicalSize.height - t.view.viewInsets.bottom) / t.view.devicePixelRatio + 1),
  );
  expect(agents.hitTestable(), findsOneWidget);
  await visible(stop);
  await t.tap(stop);
  await _until(t, () => stop.evaluate().isEmpty, seconds: 8);
  expect(stop, findsNothing);
  expect(workers, findsOneWidget);
  await t.tap(queue);
  await visible(find.text('Resume'));
  expect(stopAll, findsNothing);
  expect(followUp.hitTestable(), findsOneWidget);
  await capture('stopped');
  await dismiss();
  t.widget<EditableText>(field).focusNode.unfocus();
  await _until(t, () => t.view.viewInsets.bottom == 0);
  debugPrint('android pills: passed');
}

Future<void> _pageTurns(WidgetTester t) async {
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  final previous = binding.framePolicy;
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  addTearDown(() => binding.framePolicy = previous);
  final (socket, visit) = await mountChatNavigation(t);
  final history = <wire.TranscriptItem>[
    for (var i = 0; i < 12; i++) ...[wire.UserItem('Question $i'), wire.AssistantItem('Answer $i')],
  ];
  final field = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(EditableText));
  final viewport = find.byWidgetPredicate((w) => w is Scrollable && w.controller is TranscriptController);
  TranscriptController scroll() => t.widget<Scrollable>(viewport).controller! as TranscriptController;
  double y(String text) => t.getTopLeft(find.text(text)).dy;
  Future<void> shot(String name) async {
    debugPrint('android turns: $name');
    await t.pump(const Duration(seconds: 2));
  }

  Future<void> send(String text, {bool fresh = false, bool fling = false}) async {
    // On cold launch Flutter can paint before Android serves the view.
    for (var attempt = 0; attempt < 3; attempt++) {
      await t.tap(field);
      await _until(t, () => t.view.viewInsets.bottom > 0, seconds: 2);
      if (t.view.viewInsets.bottom > 0) break;
      t.widget<EditableText>(field).focusNode.unfocus();
      await t.pump();
    }
    expect(t.view.viewInsets.bottom, isPositive);
    t.widget<EditableText>(field).controller.text = text;
    await t.pump();
    await t.pump(TRMotion.slow);
    final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Send');
    if (fling) {
      await t.fling(viewport, const Offset(0, 160), 2200);
      await t.pump();
      expect(scroll().position.isScrollingNotifier.value, isTrue);
    }
    final previous = fresh ? null : scroll();
    final start = previous?.position.pixels ?? 0;
    final samples = <int>[];
    void sample() => samples.add(previous!.position.pixels.round());
    previous?.addListener(sample);
    await t.tap(button);
    await t.pump();
    if (fresh) {
      socket.frames.add(
        wire.Created(
          wire.ConversationSummary.fromJson({
            'id': 'fresh',
            'title': 'Fresh chat',
            'created_at': 1,
            'updated_at': 1,
          }),
        ),
      );
    }
    socket.frames
      ..add(const wire.AssistantStart())
      ..add(const wire.AssistantDelta('A short reply.'))
      ..add(const wire.TurnDone());
    if (!fresh) history.addAll([wire.UserItem(text), const wire.AssistantItem('A short reply.')]);
    await t.pump(const Duration(seconds: 1));
    previous?.removeListener(sample);
    final c = scroll();
    if (fling) await shot('fling');
    debugPrint(
      'android turns: $text $start -> $samples end=${c.position.maxScrollExtent} y=${find.text(text).evaluate().isEmpty ? "offscreen" : y(text)} ime=${t.view.viewInsets.bottom} mode=${c.mode} reduced=${c.reduceMotion}',
    );
    if (!fresh && !c.reduceMotion) {
      expect(samples.any((p) => p > start + 1 && p < c.position.maxScrollExtent - 1), isTrue);
    }
    expect(c.atTail, isTrue);
    expect(c.mode, TranscriptScrollMode.anchored);
    expect(y(text), lessThan(155));
  }

  socket.snapshot(history);
  await t.pumpAndSettle();
  await shot('initial');
  await send('First follow-up');
  await shot('sent');
  await send('Second follow-up');
  await visit('other');
  socket.snapshot(const [wire.UserItem('Another session'), wire.AssistantItem('Welcome.')]);
  await t.pumpAndSettle();
  await shot('other');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  await shot('returned');
  expect(y('Second follow-up'), lessThan(155));
  await t.drag(viewport, const Offset(0, 260));
  await t.pumpAndSettle();
  final reading = scroll().position.pixels;
  expect(scroll().mode, TranscriptScrollMode.detached);
  await visit('other');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  debugPrint('android turns: reading $reading -> ${scroll().position.pixels}');
  expect(scroll().position.pixels, closeTo(reading, 1));
  await send('From history');
  await shot('history');
  await visit(null);
  socket.snapshot(const []);
  await t.pump();
  await send('New conversation', fresh: true);
  await shot('newchat');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  await send('While scrolling', fling: true);
  await t.pumpWidget(const SizedBox.shrink());
}
