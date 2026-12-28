import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/browser_dock.dart';
import 'package:unum_app/src/chat/browser_stream.dart';
import 'package:unum_app/src/chat/queue_panel.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/demo/fixtures.dart' show previewBytes;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'capture_fonts.dart';

class _Socket implements WebSocketChannel, WebSocketSink {
  final incoming = StreamController<Object?>();
  final key = nacl.PrivateKey.generate();
  nacl.Box? box;
  final commands = <String>[];
  bool closed = false;
  @override
  int? closeCode;
  @override
  WebSocketSink get sink => this;
  @override
  Future<void> get ready async {}
  @override
  Stream<Object?> get stream => incoming.stream;
  @override
  Future<void> close([int? code, String? reason]) async {
    closed = true;
    await incoming.close();
  }

  @override
  void add(Object? data) {
    var bytes = data as Uint8List;
    if (box == null) {
      box = nacl.Box(myPrivateKey: key, theirPublicKey: nacl.PublicKey(bytes.sublist(0, 32)));
      bytes = bytes.sublist(32);
    }
    final message = jsonDecode(utf8.decode(box!.decrypt(nacl.EncryptedMessage.fromList(bytes))));
    commands.add(message['type']);
  }

  void emit(String type) {
    final head = utf8.encode(jsonEncode({'type': type, 'width': 1, 'height': 1, 'seq': 1}));
    final bytes = BytesBuilder()
      ..add((ByteData(4)..setUint32(0, head.length)).buffer.asUint8List())
      ..add(head);
    if (type == 'frame') {
      bytes.add(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
        ),
      );
    }
    incoming.add(Uint8List.fromList(box!.encrypt(bytes.toBytes())));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  final sockets = <_Socket>[];
  int lists = 0, previews = 0;
  bool manual = false;
  String origin = 'https://example.test';
  List<String> activity = [];
  List<String> names = ['one', 'two'];
  String? preview, taken;
  @override
  Future<void> takeBrowser(String id, String tab) async {
    taken = tab;
  }

  @override
  Future<List<BrowserTab>> browserTabs(String id) async {
    lists++;
    return [
      for (final tab in names)
        BrowserTab.fromJson({
          'id': tab,
          'profile': '0f7d3c1e',
          'profile_name': 'default',
          'tab': tab,
          'manual': manual,
          'origin': origin,
          'activity': activity,
        }),
    ];
  }

  @override
  Future<Uint8List> browserPreview(String id, String tab) async {
    previews++;
    preview = tab;
    if (tab == 'one') return previewBytes;
    throw const ApiException(409, 'protected page');
  }

  @override
  WebSocketChannel watchBrowserSocket(String conversation, String tab) {
    final socket = _Socket();
    sockets.add(socket);
    socket.incoming.add(Uint8List.fromList(socket.key.publicKey));
    return socket;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  testWidgets('session teardown clears browser tabs and stops polling while chat is mounted', (t) async {
    final api = _Api()..names = ['one'];
    final changes = StreamController<void>.broadcast();
    addTearDown(changes.close);
    Widget scope(CoreApi? client) => MaterialApp(
      home: BrowserTabsScope(
        api: client,
        id: 'chat',
        changes: changes.stream,
        builder: (tabs) => Text('tabs: ${tabs.length}'),
      ),
    );
    await t.pumpWidget(scope(api));
    await t.pumpAndSettle();
    expect(find.text('tabs: 1'), findsOneWidget);
    final before = api.lists;
    await t.pumpWidget(scope(null));
    changes.add(null);
    await t.pump(const Duration(seconds: 5));
    expect(find.text('tabs: 0'), findsOneWidget);
    expect(api.lists, before);
    expect(t.takeException(), isNull);
  });

  for (final mobile in [false, true]) {
    testWidgets('browser shares triggers and only previews in the open sheet (mobile: $mobile)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = mobile ? const Size(320, 680) : const Size(1120, 800);
      addTearDown(t.view.reset);
      final api = _Api()..names = [];
      final changes = StreamController<void>.broadcast();
      addTearDown(changes.close);
      const pill = ValueKey('browser-pill');
      final trigger = find.byKey(pill);
      const queue = ValueKey('queue-pill');
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: BrowserTabsScope(
                api: api,
                id: 'chat',
                changes: changes.stream,
                builder: (tabs) => QueuePanel(
                  queue: const QueueChanged(1, false, [QueuedMessage('m', 'Queued')]),
                  running: true,
                  onChange: (_) {},
                  agents: (_) => const Text('Agent list'),
                  activeCount: 1,
                  browserCount: tabs.length,
                  browser: tabs.isEmpty
                      ? null
                      : (dismiss) => BrowserDock(api: api, id: 'chat', tabs: tabs, dismiss: dismiss),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(trigger, findsNothing);
      final rail = t.getSize(find.byType(QueuePanel)).height;
      api.names = ['one', 'two', 'long tab name' * 10];
      changes.add(null);
      await t.pumpAndSettle();
      expect(find.bySemanticsLabel('Browser · 3'), findsOneWidget);
      expect(t.getSize(find.byType(QueuePanel)).height, rail);
      expect(t.getTopLeft(trigger).dy, t.getTopLeft(find.byKey(queue)).dy);
      await t.pump(const Duration(seconds: 6));
      expect(api.previews, 0);
      await t.tap(trigger);
      await t.pumpAndSettle();
      expect(api.preview, 'one');
      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(TRDrawer), mobile ? findsOneWidget : findsNothing);
      await t.ensureVisible(find.text('default · two'));
      await t.pumpAndSettle();
      await t.tap(find.text('default · two'));
      await t.pumpAndSettle();
      expect(api.preview, 'two');
      expect(find.byType(Image), findsNothing);
      expect(find.text('Preview hidden'), findsOneWidget);
      if (mobile) {
        t.view.viewInsets = const FakeViewPadding(bottom: 380);
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('Take control'));
        await t.pumpAndSettle();
        expect(find.text('Take control').hitTestable(), findsOneWidget);
        expect(t.getBottomRight(find.text('Take control')).dy, lessThanOrEqualTo(300));
        t.view.resetViewInsets();
        await t.pumpAndSettle();
        await t.tap(find.text('Take control'));
        await t.pumpAndSettle();
        expect(api.taken, 'two');
      } else {
        await t.tap(find.byKey(const ValueKey('agents-pill')));
        await t.pumpAndSettle();
        expect(find.text('Agent list'), findsOneWidget);
      }
      expect(find.byType(BrowserDock), findsNothing);
      final count = api.previews;
      await t.pump(const Duration(seconds: 6));
      expect(api.previews, count);
      await t.tap(trigger);
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel('Open browser').last);
      await t.pumpAndSettle();
      expect(find.byType(TRViewerFrame), findsOneWidget);
      expect(find.byType(TRDrawer), findsNothing);
      expect(api.sockets.single.commands, ['watch']);
      final atWatch = api.previews;
      await t.pump(const Duration(seconds: 6));
      expect(api.previews, atWatch);
      await t.tap(find.bySemanticsLabel('Minimize').last);
      await t.pumpAndSettle();
      expect(api.sockets.single.closed, isTrue);
      await t.tap(trigger);
      await t.pumpAndSettle();
      api.names = [];
      changes.add(null);
      await t.pumpAndSettle();
      expect(trigger, findsNothing);
      expect(find.byType(BrowserDock), findsNothing);
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
    });
  }

  for (final full in [false, true]) {
    testWidgets('empty tabs can be taken without preview (full: $full)', (t) async {
      final api = _Api()..origin = '';
      final tabs = await api.browserTabs('chat');
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: BrowserDock(api: api, id: 'chat', tabs: tabs, full: full),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = t.element(find.byType(BrowserDock)).l10n;
      expect(find.text(l.browserEmptyHint), findsOneWidget);
      expect(find.text(l.browserProtected), findsNothing);
      expect(api.previews, 0);
      expect(api.sockets, isEmpty);
      await t.tap(find.text(l.browserTake));
      await t.pump();
      expect(api.taken, tabs.first.id);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('newest activity with complete history (full: $full)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      t.view.padding = const FakeViewPadding(bottom: 34);
      addTearDown(t.view.reset);
      final api = _Api()
        ..manual = true
        ..origin = 'http://host.docker.internal:43310'
        ..activity = ['open', ...List.filled(10, 'key'), 'read'];
      final tabs = await api.browserTabs('chat');
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: BrowserDock(api: api, id: 'chat', tabs: tabs, full: full),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = t.element(find.byType(BrowserDock)).l10n;
      expect(find.text(l.activityReadThePage), findsOneWidget);
      expect(find.textContaining(l.activityOpenAWebsite), findsNothing);
      if (full) {
        final frame = find.byType(TRViewerFrame);
        expect(find.ancestor(of: frame, matching: find.byType(TRSurface)), findsWidgets);
        expect(t.getBottomRight(frame).dy, 810);
        expect(t.getBottomRight(find.text(l.activityReadThePage)).dy, lessThan(810));
        expect(find.byWidgetPredicate((w) => w is TRTooltip && w.message == api.origin), findsOneWidget);
        expect(t.widget<Text>(find.textContaining('http://')).data, endsWith(':43310'));
      }
      await t.tap(find.byIcon(LucideIcons.history));
      await t.pumpAndSettle();
      final entries = find.descendant(of: find.byType(TRDialog), matching: find.byType(TRNavigationRow));
      expect(entries, findsNWidgets(12));
      expect(find.descendant(of: entries.first, matching: find.text(l.activityReadThePage)), findsOneWidget);
      expect(find.descendant(of: entries.last, matching: find.text(l.activityOpenAWebsite)), findsOneWidget);
      await t.tap(find.text(l.windowClose));
      await t.pumpAndSettle();
      expect(find.byType(TRDialog), findsNothing);
    });
  }

  testWidgets('full viewer never polls, switches subscriptions and clears protected pixels', (t) async {
    final api = _Api();
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: BrowserDock(api: api, id: 'chat', full: true),
        ),
      ),
    );
    await t.pump();
    await t.pump(const Duration(seconds: 10));
    expect((api.lists, api.previews), (1, 0));
    final first = api.sockets.single;
    expect(first.commands, ['watch']);
    first.emit('protected');
    await t.pump();
    await t.pump();
    expect(find.text('Preview hidden'), findsOneWidget);
    first.emit('frame');
    first.emit('protected');
    await t.pump();
    await t.pump();
    expect(first.commands, ['watch', 'ack']);
    expect(find.byType(RawImage), findsNothing);
    await t.tap(find.text('default · two'));
    await t.pump();
    await t.pump();
    expect(first.closed, isTrue);
    expect(api.sockets.last.commands, ['watch']);
    api.manual = true;
    api.sockets.last.closeCode = 4001;
    await api.sockets.last.incoming.close();
    await t.pump();
    await t.pump(const Duration(seconds: 5));
    expect(api.sockets.length, 2);
    expect((api.lists, api.previews), (2, 0));
  });
  testWidgets('observer ignores control commands and reconnects without replay', (t) async {
    final api = _Api();
    final stream = BrowserStream.observer(
      connect: () => api.watchBrowserSocket('chat', 'tab'),
      onLink: (_) {},
      onFrame: (_) {},
      protected: () {},
    );
    stream.watch();
    await t.pump();
    stream.resize(320, 640, 2, touch: true);
    api.sockets.single.emit('dialog'); // Not even parsed by a watcher.
    await t.pump();
    stream.send('dialog', {'accept': true});
    stream.send('return');
    stream.send('text', {'text': 'x'});
    expect(api.sockets.single.commands, ['watch']);
    await api.sockets.single.incoming.close();
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(api.sockets.length, 2);
    expect(api.sockets.last.commands, ['watch']);
    stream.close();
    await t.pump(const Duration(seconds: 5));
    expect(api.sockets.last.closed, isTrue);
    expect(api.sockets.length, 2);
  });
}
