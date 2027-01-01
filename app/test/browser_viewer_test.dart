import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/browser_input.dart';
import 'package:unum_app/src/chat/browser_viewer.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/widgets.dart' show InlineError;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'capture_fonts.dart';

class _Sink implements WebSocketSink {
  _Sink(this.onData);
  final void Function(Uint8List) onData;
  @override
  void add(Object? data) => onData(data! as Uint8List);
  @override
  Future<void> close([int? code, String? reason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Plays browser-hub: opens sealed input, seals events.
class _Hub implements WebSocketChannel {
  final key = nacl.PrivateKey.generate();
  final incoming = StreamController<Object?>();
  final commands = <Map<String, dynamic>>[];
  nacl.Box? box;

  @override
  late final WebSocketSink sink = _Sink((data) {
    var sealed = data;
    if (box == null) {
      box = nacl.Box(myPrivateKey: key, theirPublicKey: nacl.PublicKey(data.sublist(0, 32)));
      sealed = data.sublist(32);
    }
    commands.add(
      jsonDecode(utf8.decode(box!.decrypt(nacl.EncryptedMessage.fromList(sealed)))) as Map<String, dynamic>,
    );
  });
  @override
  Stream<Object?> get stream => incoming.stream;
  @override
  Future<void> get ready async {}
  @override
  int? closeCode;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;

  void event(Map<String, Object?> header, [List<int> body = const []]) {
    final head = utf8.encode(jsonEncode(header));
    final plain = BytesBuilder()
      ..add((ByteData(4)..setUint32(0, head.length)).buffer.asUint8List())
      ..add(head)
      ..add(body);
    incoming.add(Uint8List.fromList(box!.encrypt(plain.toBytes())));
  }

  void dialog(String? kind, {int seq = 10, String message = 'Example'}) => event({
    'type': 'dialog',
    'seq': seq,
    'dialog': kind == null
        ? null
        : {'id': 'bee2dd08-e8ce-4f3d-b66a-0000000000$seq', 'origin': 'https://frame.test', 'kind': kind},
    'message': message,
  });

  void frame() =>
      event({'type': 'frame', 'seq': 1, 'width': 10, 'height': 10, 'sharp': false}, kTransparentImage);
  void page({
    bool editable = false,
    String origin = 'https://example.test',
    List<double> field = const [.8, .9],
  }) => event({
    'type': 'page',
    'seq': 2,
    'origin': origin,
    'editable': editable,
    'multiline': false,
    'private': false,
    'cursor': 'default',
    'field': editable ? field : null,
  });
  List<Map<String, dynamic>> of(String type) => [
    for (final c in commands)
      if (c['type'] == type) c,
  ];
}

final kTransparentImage = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _Api implements CoreApi {
  _Api([this.hub]);
  final _Hub? hub;
  @override
  WebSocketChannel? directBrowserSocket(String profile) {
    expect(profile, 'Studio');
    hub!.incoming.add(hub!.key.publicKey.toList());
    return hub;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Future<_Hub> _open(
  WidgetTester t, {
  Size size = const Size(1000, 800),
  Locale locale = const Locale('en'),
  double scale = 1,
  bool direct = false,
  bool frame = true,
}) async {
  t.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final hub = _Hub();
  await t.pumpWidget(
    MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('ko'), Locale('ja')],
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: direct
            ? BrowserViewer.direct(profile: 'Studio', api: _Api(hub))
            : BrowserViewer(
                request: BrowserHelpRequest('c', 'https://example.test', hub.key.publicKey.toList()),
                id: 'r',
                api: _Api(),
                connect: () => hub,
              ),
      ),
    ),
  );
  await t.pump(const Duration(milliseconds: 10));
  await t.pump();
  if (!frame) return hub;
  hub
    ..frame()
    ..page();
  await t.pump();
  await t.pump(const Duration(milliseconds: 20));
  return hub;
}

void main() {
  setUpAll(loadCaptureFonts);
  TestWidgetsFlutterBinding.ensureInitialized();
  final page = find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Live browser page');

  testWidgets('a prompt before the first frame sends one sealed answer only to its origin', (t) async {
    final hub = await _open(t, frame: false, size: const Size(390, 844));
    hub.dialog('prompt', message: '🦊' * 3000);
    await t.pump();
    await t.pump();
    expect(find.text('https://frame.test'), findsOneWidget);
    expect(find.text('${'🦊' * 2048}…'), findsOneWidget);
    final field = find.byType(EditableText);
    final input = t.widget<EditableText>(field);
    expect(input.obscureText, isTrue);
    expect(input.controller.text, isEmpty);
    await t.enterText(field, 'Demo');
    await t.testTextInput.receiveAction(TextInputAction.done);
    hub
      ..frame()
      ..page(editable: true)
      ..dialog('prompt');
    await t.pump();
    expect(page, findsNothing);
    expect(hub.of('dialog'), isEmpty);
    expect(hub.of('text'), isEmpty);
    await t.ensureVisible(find.text('Send'));
    await t.tap(find.text('Send'));
    await t.tap(find.text('Cancel'));
    await t.pump();
    expect(input.controller.text, isEmpty);
    expect(hub.of('dialog').single, containsPair('text', 'Demo'));
    expect(hub.of('dialog').single['origin'], 'https://frame.test');
    expect(hub.of('dialog').single['id'], 'bee2dd08-e8ce-4f3d-b66a-000000000010');
    expect(hub.of('dialog').single['accept'], isTrue);
    hub.dialog(null, seq: 11);
    await t.pump();
    await t.pump();
    expect(t.widget<EditableText>(field).controller.text, isEmpty);
    expect(page, findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('direct dialog replacement drops private input and disposal never answers', (t) async {
    final hub = await _open(t, direct: true);
    hub.dialog('prompt');
    await t.pump();
    await t.pump();
    final field = find.byType(EditableText).last;
    await t.enterText(field, 'Demo');
    hub.dialog('prompt', seq: 11);
    await t.pump();
    await t.pump();
    expect(t.widget<EditableText>(field).controller.text, isEmpty);
    await t.enterText(field, '가' * 2800);
    await t.tap(find.text('Send'));
    await t.pump();
    expect(find.textContaining('This response is too long'), findsOneWidget);
    expect(hub.of('dialog'), isEmpty);
    await t.enterText(field, 'Draft');
    await t.tap(find.text('Cancel'));
    expect(hub.of('dialog').single['accept'], isFalse);
    expect(hub.of('dialog').single['text'], isNull);
    hub.dialog('beforeunload', seq: 12);
    await t.pump();
    await t.pump();
    expect(find.text('Stay'), findsOneWidget);
    await t.tap(find.text('Leave'));
    expect(hub.of('dialog').last['accept'], isTrue);
    expect(hub.of('dialog').last['text'], isNull);
    hub.dialog('confirm', seq: 13);
    await t.pump();
    expect(find.text('Confirm'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    expect(hub.of('dialog'), hasLength(2));
  });

  testWidgets('developer tab seals navigation and has no return action', (t) async {
    final hub = await _open(t, direct: true, size: const Size(390, 844));
    expect(find.text('Hand back'), findsNothing);
    await t.enterText(find.byType(EditableText), 'example.org/hello');
    await t.testTextInput.receiveAction(TextInputAction.go);
    await t.pump();
    expect(hub.of('navigate').single['url'], 'https://example.org/hello');
    await t.pumpWidget(const SizedBox.shrink());
    expect(hub.of('return'), isEmpty);
  });

  testWidgets('sign-in opens the approved address, falls back once and reports after closing', (t) async {
    final hub = _Hub();
    final reports = <bool>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: BrowserViewer.signIn(
            profile: 'Work',
            addresses: const ['https://store.test/account', 'https://store.test'],
            api: _Api(),
            connect: () => hub..incoming.add(hub.key.publicKey.toList()),
            onClosed: reports.add,
          ),
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 10));
    await t.pump();
    hub.frame();
    await t.pump();
    expect(hub.of('navigate').map((c) => c['url']), ['https://store.test/account']);
    expect(find.byType(EditableText), findsNothing, reason: 'no free address entry');
    hub.dialog('alert');
    await t.pump();
    await t.pump();
    expect(hub.of('dialog'), isEmpty);
    await t.tap(find.text('Dismiss'));
    expect(hub.of('dialog').single['accept'], isFalse);
    expect(hub.of('dialog').single['text'], isNull);
    hub.dialog(null, seq: 11);
    await t.pump();
    hub.event({'type': 'navigation_failed', 'seq': 2});
    await t.pump();
    expect(hub.of('navigate').last['url'], 'https://store.test');
    hub.event({'type': 'navigation_failed', 'seq': 3});
    await t.pump();
    expect(hub.of('navigate'), hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
    expect(reports, isEmpty, reason: 'the server is still closing the session');
    await hub.incoming.close();
    await t.pump();
    expect(reports, [true]);
  });

  testWidgets('a refused sign-in says so and reports that no page was shown', (t) async {
    final reports = <bool>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: BrowserViewer.signIn(
            profile: 'Work',
            addresses: const [],
            api: _Api(),
            connect: () => null,
            onClosed: reports.add,
          ),
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 10));
    await t.pump();
    expect(find.textContaining('Could not open the sign-in page.'), findsOneWidget);
    expect(find.textContaining('Your saved data is unchanged'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
    expect(reports, [false]);
  });

  testWidgets('the panel sizes the page and the mouse acts on it directly', (t) async {
    final hub = await _open(t);
    final box = t.getRect(page);
    final resize = hub.commands.first;
    expect(resize['type'], 'resize');
    expect(
      (resize['width'], resize['height'], resize['touch']),
      (box.width.round(), box.height.round(), false),
    );

    final mouse = await t.startGesture(box.center, kind: PointerDeviceKind.mouse);
    await mouse.up();
    final clicks = hub.of('pointer').where((c) => c['phase'] != 'move').toList();
    expect([for (final c in clicks) c['phase']], ['down', 'up']);
    expect(clicks.first['x'], closeTo(.5, .01));
    expect(clicks.first['button'], 'left');

    final right = await t.startGesture(box.center, kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
    await right.up();
    expect(hub.of('pointer').where((c) => c['phase'] == 'down').last['button'], 'right');

    await t.sendEventToBinding(
      PointerScrollEvent(
        position: box.center,
        scrollDelta: const Offset(0, 40),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await t.sendEventToBinding(
      PointerScrollEvent(
        position: box.center,
        scrollDelta: const Offset(0, 30),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await t.pump(const Duration(milliseconds: 20));
    expect(hub.of('wheel').single['dy'], 70, reason: 'one message per display frame');
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a phone sends touches and keeps the page size when the keyboard opens', (t) async {
    final hub = await _open(t, size: const Size(390, 844));
    expect(hub.commands.first['touch'], true);
    expect(t.testTextInput.isVisible, false);
    final finger = await t.startGesture(t.getCenter(page));
    await finger.moveBy(const Offset(0, -60));
    await t.pump(const Duration(milliseconds: 20));
    await finger.up();
    expect([for (final c in hub.of('touch')) c['phase']], ['down', 'move', 'up']);

    hub.page(editable: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    expect(t.testTextInput.isVisible, true);
    final before = t.getSize(page);
    final top = t.getTopLeft(page).dy;
    t.view.viewInsets = const FakeViewPadding(bottom: 336);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(t.getSize(page), before);
    expect(t.getTopLeft(page).dy, lessThan(top), reason: 'the focused field moves above the keyboard');
    expect(hub.of('resize'), hasLength(1));
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Next field'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a phone keyboard dismissed by the system reopens on the next field', (t) async {
    final hub = await _open(t, size: const Size(390, 844));
    final hide = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Hide keyboard');
    hub.page(editable: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    t.view.viewInsets = const FakeViewPadding(bottom: 336);
    await t.pump();
    expect(hide, findsOneWidget);

    // Back or an app switch: the keyboard goes away without a message.
    t.view.viewInsets = FakeViewPadding.zero;
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(hide, findsNothing);

    // Another field, while the page was already editable.
    await t.tapAt(t.getCenter(page));
    hub.page(editable: true, field: [.1, .2]);
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    expect(hide, findsOneWidget);
    expect(t.testTextInput.isVisible, true);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a phone keyboard that fails to appear is requested again once', (t) async {
    final hub = await _open(t, size: const Size(390, 844));
    hub.page(editable: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    int shows() => t.testTextInput.log.where((c) => c.method == 'TextInput.show').length;
    int hides() => t.testTextInput.log.where((c) => c.method == 'TextInput.hide').length;
    final (shown, hidden) = (shows(), hides());
    await t.pump(const Duration(milliseconds: 2600));
    // The first request succeeds late, just as it is being repeated.
    t.view.viewInsets = const FakeViewPadding(bottom: 336);
    await t.pump(const Duration(milliseconds: 50));
    t.view.viewInsets = FakeViewPadding.zero;
    await t.pump(const Duration(milliseconds: 200));
    expect((shows(), hides()), (shown + 1, hidden + 1));
    // A physical keyboard never covers the page: do not keep cycling.
    await t.pump(const Duration(seconds: 5));
    expect((shows(), hides()), (shown + 1, hidden + 1));
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('the frame holds still across keyboard, refusal and loading', (t) async {
    final hub = await _open(t, size: const Size(390, 844));
    final commands = find.descendant(of: find.byType(TRViewerToolbar), matching: find.byType(TRIconButton));
    List<Rect> geometry() => [
      t.getRect(find.byType(TRPaneHeader)),
      t.getRect(find.byType(TRViewerToolbar)),
      t.getRect(page),
      for (final e in commands.evaluate()) t.getRect(find.byWidget(e.widget)),
    ];
    final before = geometry();
    expect(commands, findsNWidgets(6));
    hub.page(editable: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    expect(geometry(), before);
    hub.event({'type': 'return_refused', 'seq': 3});
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    expect(find.byType(TRAlert), findsOneWidget);
    expect(geometry(), before);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a long host keeps its domain, and an insecure one its scheme', (t) async {
    final hub = await _open(t, size: const Size(390, 844));
    hub.page(origin: 'https://secure.signin.accounts.eu-west.example.test');
    await t.pump();
    final shown = t.widget<Text>(find.textContaining('example.test')).data!;
    expect(shown, startsWith('…'));
    expect(shown, endsWith('example.test'));
    const origin = 'http://host.docker.internal:43310';
    hub.page(origin: origin);
    await t.pump();
    expect(find.byWidgetPredicate((w) => w is TRTooltip && w.message == origin), findsOneWidget);
    expect(t.widget<Text>(find.textContaining('http://')).data, endsWith(':43310'));
    hub.page(origin: 'http://a.test');
    await t.pump();
    expect(find.text('http://a.test'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final language in ['en', 'ko', 'ja']) {
    for (final (width, scale) in [(320.0, 1.0), (360.0, 1.5), (390.0, 2.0), (1000.0, 1.0)]) {
      testWidgets('chrome fits $language at $width / $scale', (t) async {
        final hub = await _open(t, size: Size(width, 844), locale: Locale(language), scale: scale);
        hub.page(editable: true, origin: 'https://secure.signin.accounts.eu-west.example.test');
        hub.event({'type': 'return_refused', 'seq': 3});
        await t.pump();
        await t.pump(const Duration(milliseconds: 20));
        expect(t.takeException(), isNull);
        final screen = Offset.zero & Size(width, 844);
        final buttons = find.byWidgetPredicate((w) => w is TRIconButton || w is TRButton);
        final rects = [for (final e in buttons.evaluate()) t.getRect(find.byWidget(e.widget))];
        // Close, hand back, three travel and three keyboard commands.
        expect(rects, hasLength(greaterThanOrEqualTo(8)));
        for (final r in rects) {
          expect(
            screen.contains(r.topLeft) && screen.contains(r.bottomRight - const Offset(1, 1)),
            isTrue,
            reason: '$r',
          );
        }
        final alert = t.getRect(find.byType(TRAlert));
        expect(alert.top, greaterThanOrEqualTo(t.getRect(find.byType(TRPaneHeader)).bottom));
        await t.pumpWidget(const SizedBox());
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  testWidgets('keys go to the page, and input follows a site change', (t) async {
    final hub = await _open(t);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyA);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect([for (final c in hub.of('key')) (c['key'], c['modifiers'])], [('Tab', 0), ('a', 2)]);
    hub.page(origin: 'https://login.example.test');
    await t.pump();
    expect(find.text('login.example.test'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    expect(hub.of('key').last['origin'], 'https://login.example.test');
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a refused return keeps the page usable', (t) async {
    final hub = await _open(t);
    await t.tap(find.text('Hand back'));
    await t.pump();
    expect(hub.of('return'), hasLength(1));
    hub.event({'type': 'return_refused', 'seq': 3});
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('clear all passwords and text you entered'), findsOneWidget);
    await t.tap(find.text('Dismiss'));
    await t.pump();
    expect(find.byType(TRAlert), findsNothing);
    expect(hub.of('return'), hasLength(1));
    expect(hub.of('pointer'), isEmpty);
    await t.tap(find.text('Hand back'));
    expect(hub.of('return'), hasLength(2));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 10));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  group('keyboard and IME', () {
    late List<String> sent;
    late BrowserTextInput input;
    const pad = '\u200b\u200b\u200b\u200b\u200b\u200b\u200b\u200b';
    TextEditingValue value(String text, [TextRange composing = TextRange.empty]) => TextEditingValue(
      text: '$pad$text',
      selection: TextSelection.collapsed(offset: pad.length + text.length),
      composing: composing,
    );
    TextRange last(int from, int to) => TextRange(start: pad.length + from, end: pad.length + to);
    setUp(() {
      sent = [];
      input = BrowserTextInput((type, [fields = const {}]) {
        sent.add('$type:${fields['text'] ?? fields['key']}');
      }, onClosed: () {});
    });

    test('Hangul composes in place and commits once', () {
      input
        ..updateEditingValue(value('ㅎ', last(0, 1)))
        ..updateEditingValue(value('하', last(0, 1)))
        ..updateEditingValue(value('한', last(0, 1)))
        ..updateEditingValue(value('한그', last(1, 2)))
        ..updateEditingValue(value('한글', last(1, 2)))
        ..updateEditingValue(value('한글'));
      expect(sent, ['compose:ㅎ', 'compose:하', 'compose:한', 'text:한', 'compose:그', 'compose:글', 'text:글']);
    });

    test('cancelled composition clears it, corrections replace text', () {
      input
        ..updateEditingValue(value('ㅎ', last(0, 1)))
        ..updateEditingValue(value(''));
      expect(sent, ['compose:ㅎ', 'compose:']);
      sent.clear();
      input
        ..updateEditingValue(value('teh'))
        ..updateEditingValue(value('the'));
      expect(sent, ['text:teh', 'key:Backspace', 'key:Backspace', 'text:he']);
    });

    test('backspace works before anything was typed', () {
      input.updateEditingValue(TextEditingValue(text: pad.substring(1)));
      expect(sent, ['key:Backspace']);
    });

    test('paste keeps line breaks', () {
      input.paste('a\r\nb');
      expect(sent, ['text:a', 'key:Enter', 'text:b']);
    });
  });

  for (final language in ['en', 'ko', 'ja']) {
    testWidgets('service workers are opt-in for the direct tab only ($language)', (t) async {
      final hub = await _open(t, direct: true, locale: Locale(language), size: const Size(390, 844));
      final toggle = find.byType(TRSwitch);
      expect(t.widget<TRSwitch>(toggle).checked, isFalse);
      await t.tap(toggle);
      await t.pump();
      final command = hub.of('service_workers').single;
      expect((command['origin'], command['enabled']), ('https://example.test', true));
      hub.event({'type': 'service_workers', 'seq': 4, 'enabled': true});
      await t.pump();
      expect(t.widget<TRSwitch>(toggle).checked, isTrue);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('blank handoff navigates before a frame without sharing address input', (t) async {
    final hub = await _open(t, frame: false);
    expect(find.byType(TRSwitch), findsNothing);
    hub.page(origin: '');
    await t.pump();
    final field = find.byType(TRTextField);
    for (final bad in ['file:///tmp', 'https://user:pass@host.test', 'javascript:alert(1)']) {
      await t.tap(field);
      await t.pump();
      await t.enterText(field, bad);
      await t.testTextInput.receiveAction(TextInputAction.go);
      await t.pump();
      expect(hub.of('navigate'), isEmpty);
    }
    await t.tap(field);
    await t.pump();
    await t.enterText(field, 'shop.test/cart?example=1');
    await t.pump();
    expect(t.widget<TRTextField>(field).controller!.text, 'shop.test/cart?example=1');
    expect(t.widget<TRTextField>(field).enabled, isTrue);
    await t.tap(find.bySemanticsLabel('Go').last);
    await t.pump();
    final command = hub.of('navigate').single;
    expect(command['origin'], '');
    expect(command['url'], 'https://shop.test/cart?example=1');
    expect(hub.of('text'), isEmpty);
    expect(t.widget<TRTextField>(field).controller!.text, isEmpty);
    hub.event({'type': 'navigation_failed', 'seq': 3});
    await t.pump();
    expect(find.byType(InlineError), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('popup uses sealed source origin and waits for an explicit decision', (t) async {
    final hub = await _open(t);
    const id = 'bee2dd08-e8ce-4f3d-b66a-000000000011';
    hub.event({'type': 'popup', 'seq': 3, 'origin': 'https://shop.test', 'id': id});
    await t.pump();
    expect(find.text('https://shop.test'), findsOneWidget);
    expect(hub.of('popup'), isEmpty);
    expect(hub.of('navigate'), isEmpty);
    await t.tap(find.text('Open'));
    await t.pump();
    final reply = hub.of('popup').single;
    expect((reply['id'], reply['origin'], reply['open']), (id, 'https://example.test', true));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a blocked address is explained at the field until it changes', (t) async {
    final hub = await _open(t, direct: true);
    final field = find.byType(TRTextField);
    await t.enterText(field, 'ftp://example.test');
    await t.testTextInput.receiveAction(TextInputAction.go);
    await t.pump();
    expect(find.byType(InlineError), findsOneWidget);
    expect(t.widget<TRTextField>(field).invalid, isTrue);
    expect(hub.of('navigate'), isEmpty);
    await t.enterText(field, 'example.test');
    await t.pump();
    expect(find.byType(InlineError), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
