import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/chat_settings_page.dart';
import 'package:unum_app/src/pages/developer_page.dart';
import 'package:unum_app/src/pages/instructions_page.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session({bool connected = true}) : super.demo() {
    stage = AppStage.ready;
    developer = true;
    activity.resources.reload = null;
    if (connected) emit(0);
  }

  @override
  final _Api api = _Api();

  int disableCalls = 0;
  @override
  Future<void> setDeveloper(bool enabled) async {
    disableCalls++;
    throw const ApiException(503, 'Disable failed');
  }

  void emit(int version) => activity.accept({
    'type': version == 0 ? 'snapshot' : 'resources_changed',
    'activities': [],
    'resources': {
      'instance_id': 'test',
      'projects': 0,
      'conversations': 0,
      'collections': {'instructions': version, 'envs': version, 'chat_settings': version},
    },
  });
}

class _Api implements CoreApi {
  List<String> environments = ['desk', 'lab'];

  @override
  Future<List<EnvInfo>> envs() async => [
    for (final name in environments)
      EnvInfo.fromJson({
        'name': name,
        'state': 'connected',
        'mcp_config': true,
        'mcp_servers': [
          {'name': '$name-server', 'transport': 'stdio', 'state': 'ready', 'tools': 1},
        ],
        'mcp_tools': {
          '$name-server': ['read'],
        },
      }),
  ];

  @override
  Future<List<McpServerInfo>> mcpServers() async => [];

  @override
  Future<String> mcpAccess() async => 'use';

  int chatReads = 0;
  Completer<ChatSettings>? pendingChat;
  final modes = {'defaultSendMode': 'steer', 'steeringMode': 'all', 'followUpMode': 'one-at-a-time'};
  @override
  Future<ChatSettings> chatSettings() async {
    chatReads++;
    return pendingChat?.future ?? ChatSettings.fromJson(modes);
  }

  @override
  Future<ChatSettings> updateChatSetting(ChatSetting field, String value) async {
    modes[field.name] = value;
    return chatSettings();
  }

  @override
  Future<List<BrowserProfile>> browserProfiles() async => [
    BrowserProfile('default', 'default'),
    BrowserProfile('Studio', 'Studio'),
  ];

  @override
  Future<PromptBlocks> prompts() async => const PromptBlocks(revision: 0, blocks: []);

  Completer<AgentProfiles>? pending;
  String content = 'initial';

  @override
  Future<AgentProfiles> agents() async {
    final read = pending;
    pending = null;
    if (read != null) return read.future;
    return AgentProfiles(
      revision: 1,
      defaultId: 'a',
      agents: [AgentProfile(id: 'a', name: 'Unum', instructions: content)],
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Future<_Session> _mount(WidgetTester t, Widget Function(_Session) page, {bool settle = true}) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: page(session)),
    ),
  );
  if (settle) await t.pumpAndSettle();
  return session;
}

void main() {
  testWidgets('a late pre-snapshot response cannot replace the post-snapshot read', (t) async {
    final s = _Session(connected: false);
    addTearDown(s.dispose);
    final pending = Completer<ChatSettings>();
    final old = ChatSettings.fromJson(s.api.modes);
    s.api.pendingChat = pending;
    s.queries.warmSettings();
    await t.pump();
    s.api.pendingChat = null;
    s.api.modes['defaultSendMode'] = 'interrupt';
    s.emit(0);
    s.queries.warmSettings();
    await t.pump();
    pending.complete(old);
    await t.pump();
    expect(s.api.chatReads, 2);
    expect(s.queries.peek(Queries.chatSettings)!.defaultSendMode.wire, 'interrupt');
  });

  for (final boundary in ['first snapshot', 'disconnect', 'server restart', 'reconnect']) {
    testWidgets('revalidate a warm chat setting across $boundary', (t) async {
      final s = _Session(connected: boundary != 'first snapshot');
      addTearDown(s.dispose);
      s.queries.warmSettings();
      await t.pump();
      s.api.modes['defaultSendMode'] = 'interrupt';
      if (boundary == 'disconnect' || boundary == 'reconnect') s.activity.resources.disconnect();
      if (boundary != 'disconnect') {
        s.activity.accept({
          'type': 'snapshot',
          'activities': [],
          'resources': {
            'instance_id': boundary == 'server restart' ? 'new' : 'test',
            'projects': 0,
            'conversations': 0,
            'collections': {'chat_settings': boundary == 'first snapshot' ? 1 : 0},
          },
        });
      }
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(body: ChatSettingsPage(session: s)),
        ),
      );
      expect(find.byType(TRSkeleton), findsNothing);
      await t.pumpAndSettle();
      expect(s.api.chatReads, 2);
      final field = find.byKey(const ValueKey(ChatSetting.defaultSendMode));
      expect(t.widget<TRSelect<String>>(field).value, 'interrupt');
    });
  }

  testWidgets('warm navigation reuses reads; reconnect and invalidation still refresh', (t) async {
    final s = _Session();
    addTearDown(s.dispose);
    s.queries.warmSettings();
    s.queries.warmSettings();
    await t.pump();
    expect(s.api.chatReads, 1);
    Future<void> open() => t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: ChatSettingsPage(session: s)),
      ),
    );
    await open();
    expect(find.byType(TRSkeleton), findsNothing);
    await t.pumpAndSettle();
    expect(s.api.chatReads, 1);
    s.activity.resources.disconnect();
    s.emit(0);
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(s.api.chatReads, 2);
    await t.pumpWidget(const SizedBox.shrink());
    s.emit(1);
    await open();
    expect(find.byType(TRSkeleton), findsNothing);
    await t.pumpAndSettle();
    expect(s.api.chatReads, 3);
  });

  for (final width in [360.0, 1280.0]) {
    testWidgets('chat settings keep labels, values and arrows aligned while loading at $width', (t) async {
      await t.binding.setSurfaceSize(Size(width, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final pending = Completer<ChatSettings>();
      final s = await _mount(t, (s) {
        s.api.pendingChat = pending;
        return ChatSettingsPage(session: s);
      }, settle: false);
      final l = t.element(find.byType(ChatSettingsPage)).l10n;
      final fields = find.byType(TRSelect<String>);
      final arrows = find.descendant(of: fields, matching: find.byIcon(LucideIcons.chevronDown));
      expect(arrows, findsNWidgets(3));
      expect(find.byType(TRSkeleton), findsNWidgets(3));
      expect(find.bySemanticsLabel('${l.chatDefaultSend}, ${l.demoLoading}'), findsOneWidget);
      expect(t.widgetList<TRSelect<String>>(fields).every((field) => !field.enabled), isTrue);
      List<Rect> bounds() => [
        for (var i = 0; i < 3; i++) ...[t.getRect(fields.at(i)), t.getRect(arrows.at(i))],
        for (final title in [l.chatDefaultSend, l.chatSteerHandling, l.chatQueueHandling])
          t.getRect(find.text(title)),
      ];
      final loading = bounds();
      pending.complete(ChatSettings.fromJson(s.api.modes));
      await t.pumpAndSettle();
      expect(find.byType(TRSkeleton), findsNothing);
      for (final field in t.widgetList<TRSelect<String>>(fields)) {
        expect(field.inlineValue, isTrue);
        expect(field.helperText, isNull);
        for (final item in field.items) {
          expect(item.description, isNotNull);
          expect(find.text(item.description!), findsNothing);
        }
      }
      expect(bounds(), loading);
      expect(t.widgetList<TRSelect<String>>(fields).every((field) => field.enabled), isTrue);
    });
  }

  testWidgets('option explanations are visible only while choosing', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final s = await _mount(t, (s) => ChatSettingsPage(session: s));
    final l = t.element(find.byType(ChatSettingsPage)).l10n;
    await t.tap(find.text(l.chatDefaultSend));
    await t.pumpAndSettle();
    for (final help in [l.sendModeSteerHelp, l.sendModeQueueHelp, l.sendModeInterruptHelp]) {
      expect(find.text(help), findsOneWidget);
    }
    await t.tap(find.text(l.sendModeInterrupt));
    await t.pumpAndSettle();
    expect(find.text(l.sendModeInterruptHelp), findsNothing);
    expect(find.text(l.sendModeInterrupt), findsOneWidget);
    expect(s.api.modes['defaultSendMode'], 'interrupt');
    await t.tap(find.text(l.chatSteerHandling));
    await t.pumpAndSettle();
    expect(find.byType(TRDrawer), findsOneWidget);
    expect(find.text(l.chatSteerAllOption), findsOneWidget);
    await t.tap(find.text(l.chatSteerOneOption));
    await t.pumpAndSettle();
    expect(find.text(l.chatSteerOneOption), findsNothing);
    expect(s.api.modes['steeringMode'], 'one-at-a-time');
  });

  testWidgets('chat modes save independently and refresh on changes from another device', (t) async {
    final s = await _mount(t, (s) => ChatSettingsPage(session: s));
    TRSelect<String> control(ChatSetting field) => t.widget(find.byKey(ValueKey(field)));
    expect(control(ChatSetting.defaultSendMode).value, 'steer');
    expect(control(ChatSetting.steeringMode).value, 'all');
    expect(control(ChatSetting.followUpMode).value, 'one-at-a-time');
    control(ChatSetting.defaultSendMode).onValueChange!('follow-up');
    await t.pumpAndSettle();
    control(ChatSetting.steeringMode).onValueChange!('one-at-a-time');
    await t.pumpAndSettle();
    expect(s.api.modes, {
      'defaultSendMode': 'follow-up',
      'steeringMode': 'one-at-a-time',
      'followUpMode': 'one-at-a-time',
    });
    s.api.modes['followUpMode'] = 'all';
    s.emit(1);
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(control(ChatSetting.followUpMode).value, 'all');
    expect(control(ChatSetting.steeringMode).value, 'one-at-a-time');
    expect(control(ChatSetting.defaultSendMode).value, 'follow-up');
  });

  testWidgets('MCP shows remaining servers on the first refresh after the selected environment disappears', (
    t,
  ) async {
    final s = await _mount(t, (s) => McpSettings(session: s));
    expect(find.text('lab-server'), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.listFilter));
    await t.pumpAndSettle();
    await t.tap(find.text('desk'));
    await t.pumpAndSettle();
    expect(find.text('desk-server'), findsOneWidget);
    expect(find.text('lab-server'), findsNothing);

    s.api.environments = ['lab'];
    s.emit(1);
    await t.pump(const Duration(seconds: 2));
    expect(find.text('desk-server'), findsNothing);
    expect(find.text('lab-server'), findsOneWidget);
  });

  testWidgets('developer options omit browser control and report a failed toggle once', (t) async {
    final s = await _mount(t, (s) => DeveloperPage(session: s));
    final l = t.element(find.byType(DeveloperPage)).l10n;
    expect(find.text(l.directBrowserOpen), findsNothing);
    await t.tap(find.text(l.developerHint));
    await t.pumpAndSettle();
    expect(find.text('Disable failed'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(s.disableCalls, 1);
  });

  testWidgets('instructions refresh clean text but not a draft begun during a read', (t) async {
    final s = await _mount(t, (s) => InstructionsPage(session: s, id: 'a'));
    final field = find.byType(EditableText).at(2);
    String text() => t.widget<EditableText>(field).controller.text;
    s.api.content = 'updated';
    s.emit(1);
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(text(), 'updated');
    final read = s.api.pending = Completer<AgentProfiles>();
    s.emit(2);
    await t.pump(const Duration(seconds: 2));
    expect(s.api.pending, isNull);
    await t.enterText(field, 'local draft');
    read.complete(
      const AgentProfiles(
        revision: 2,
        defaultId: 'a',
        agents: [AgentProfile(id: 'a', name: 'Unum', instructions: 'elsewhere')],
      ),
    );
    await t.pumpAndSettle();
    expect(text(), 'local draft');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
