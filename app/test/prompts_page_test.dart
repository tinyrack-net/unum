import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/prompts.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/prompts_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/pages/system_prompts_page.dart';
import 'package:unum_app/src/session.dart';

/// The demo rules (revision, limits, null defaults) behind the real pages.
class _Api implements CoreApi {
  PromptJson state = demoPrompts();
  final writes = <PromptBlocks>[];
  ApiException? failure;
  Completer<void>? gate;

  @override
  Future<PromptBlocks> prompts() async => PromptBlocks.fromJson(state);

  @override
  Future<PromptBlocks> savePrompts(PromptBlocks value) async {
    writes.add(value);
    await gate?.future;
    if (failure case final e?) throw e;
    final (code, data) = saveDemoPrompts(state, value.toJson());
    if (code != 200) throw ApiException(code, data['error'] as String);
    return PromptBlocks.fromJson(state = data);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

late AppLocalizations l;

Future<_Session> _open(WidgetTester t, String path, {_Session? session}) async {
  final s = session ?? _Session();
  if (session == null) addTearDown(s.dispose);
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(900, 4200);
  addTearDown(t.view.reset);
  final router = GoRouter(
    initialLocation: path,
    routes: [
      GoRoute(
        path: '/settings/developer/prompts',
        builder: (_, _) => PromptsPage(session: s),
        routes: [
          GoRoute(
            path: 'system',
            builder: (_, _) => SystemPromptsPage(session: s, leading: const SettingsUp()),
            routes: [
              GoRoute(
                path: ':id',
                onExit: (_, _) => s.settingsExits.check(SettingsDraft.prompt),
                builder: (_, state) => PromptEditor(
                  key: ValueKey(state.uri.path),
                  session: s,
                  id: state.pathParameters['id']!,
                  leading: const SettingsUp(),
                ),
              ),
            ],
          ),
          GoRoute(
            path: ':group',
            builder: (_, state) =>
                PromptGroupPage(session: s, id: state.pathParameters['group']!, leading: const SettingsUp()),
            routes: [
              GoRoute(
                path: ':id',
                builder: (_, state) => PromptReferencePage(
                  session: s,
                  group: state.pathParameters['group']!,
                  id: state.pathParameters['id']!,
                  leading: const SettingsUp(),
                ),
              ),
            ],
          ),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  await t.pumpWidget(
    MaterialApp.router(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      routerConfig: router,
      builder: (_, child) => TRFeedbackRegion(
        semanticLabel: 'Status',
        child: Scaffold(body: child),
      ),
    ),
  );
  await t.pumpAndSettle();
  l = lookupAppLocalizations(const Locale('en'));
  return s;
}

Finder _row(String name) => find.widgetWithText(TRNavigationRow, name);
List<String> _names(WidgetTester t) => [
  for (final row in t.widgetList<TRNavigationRow>(
    find.byWidgetPredicate((w) => w is TRNavigationRow && w.reorderHandle != null),
  ))
    (row.label as Text).data!,
];
Finder get _editor => find.byType(EditableText).last;
String _text(WidgetTester t) => t.widget<EditableText>(_editor).controller.text;
VoidCallback? _save(WidgetTester t) => t
    .widget<TRIconButton>(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave))
    .onPressed;
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _drainToasts(WidgetTester t) async {
  await t.pump(const Duration(seconds: 8));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('rows show order, kind, condition and state; the switch does not open the detail', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    expect(_names(t).take(4), ['Core principles', 'Tool guidance', 'Reply format', 'Background work']);
    expect(_names(t), hasLength(14));
    expect(find.text(l.promptOrderHint), findsOneWidget);
    expect(find.text('Fixed · Always · Edited'), findsOneWidget);
    expect(find.text('Custom · Always'), findsOneWidget);
    expect(find.text('Dynamic · When the browser is available · Off'), findsOneWidget);
    await _tap(t, find.descendant(of: _row('Browser'), matching: find.byType(TRSwitch)));
    expect(find.byType(PromptEditor), findsNothing);
    expect(s.api.writes.single.revision, 1);
    expect(s.api.writes.single.blocks.firstWhere((b) => b.id == 'browser').enabled, isTrue);
    expect(find.text('Dynamic · When the browser is available'), findsOneWidget);
    await _tap(t, find.text('Browser'));
    expect(find.byType(PromptEditor), findsOneWidget);
  });

  testWidgets('dragging a handle saves the new order', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    final handles = find.byIcon(LucideIcons.gripVertical);
    final step = t.getCenter(handles.at(1)).dy - t.getCenter(handles.at(0)).dy;
    final drag = await t.startGesture(t.getCenter(handles.at(0)));
    await t.pump(const Duration(milliseconds: 50));
    for (var i = 0; i < 8; i++) {
      await drag.moveBy(Offset(0, step * 1.3 / 8));
      await t.pump(const Duration(milliseconds: 30));
    }
    await drag.up();
    await t.pumpAndSettle();
    expect(_names(t).take(3), ['Tool guidance', 'Core principles', 'Reply format']);
    expect(s.api.writes.single.blocks.take(3).map((b) => b.id), ['tools', 'base', demoCustomPrompt]);
    expect(find.byType(PromptEditor), findsNothing);
  });

  testWidgets('Alt+Page keys move the focused row and keep its focus', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    Focus.of(t.element(find.text('Tool guidance'))).requestFocus();
    await t.pump();
    Future<void> press(LogicalKeyboardKey key) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await t.pumpAndSettle();
    }

    await press(LogicalKeyboardKey.pageDown);
    expect(_names(t).take(3), ['Core principles', 'Reply format', 'Tool guidance']);
    await press(LogicalKeyboardKey.pageUp);
    await press(LogicalKeyboardKey.pageUp);
    expect(_names(t).first, 'Tool guidance');
    await press(LogicalKeyboardKey.pageUp);
    expect(s.api.writes, hasLength(3));
  });

  testWidgets('screen readers can move a row', (t) async {
    final handle = t.ensureSemantics();
    final s = await _open(t, '/settings/developer/prompts/system');
    final actions = <String>{};
    void visit(Element e) {
      if (e.widget case Semantics(:final properties)) {
        actions.addAll(properties.customSemanticsActions?.keys.map((a) => a.label!) ?? const []);
        final move = properties.customSemanticsActions?.entries
            .where((a) => a.key.label == 'Move down')
            .firstOrNull;
        if (move != null && s.api.writes.isEmpty) move.value();
      }
      e.visitChildren(visit);
    }

    visit(t.element(find.byType(SystemPromptsPage)));
    await t.pumpAndSettle();
    expect(actions, containsAll(['Move up', 'Move down']));
    expect(_names(t).take(2), ['Tool guidance', 'Core principles']);
    handle.dispose();
  });

  testWidgets('a failed toggle restores the row and shows the error', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    s.api.failure = const ApiException(503, 'Unavailable');
    final gate = s.api.gate = Completer<void>();
    final toggle = find.descendant(of: _row('Tool guidance'), matching: find.byType(TRSwitch));
    await t.tap(toggle);
    await t.pump();
    expect(t.widget<TRSwitch>(toggle).checked, isFalse);
    gate.complete();
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(toggle).checked, isTrue);
    expect(find.text('Unavailable'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await _drainToasts(t);
  });

  testWidgets('changes during a save are sent once with the new revision', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    final gate = s.api.gate = Completer<void>();
    for (final name in ['Tool guidance', 'Notes', 'Past chats']) {
      await t.tap(find.descendant(of: _row(name), matching: find.byType(TRSwitch)));
      await t.pump();
    }
    expect(s.api.writes, hasLength(1));
    gate.complete();
    await t.pumpAndSettle();
    expect(s.api.writes.map((w) => w.revision), [1, 2]);
    final off = PromptBlocks.fromJson(s.api.state).blocks.where((b) => !b.enabled).map((b) => b.id);
    expect(off, ['tools', 'browser', 'notes', 'chats']);
  });

  testWidgets('a stale list reloads the latest blocks', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    final (_, remote) = saveDemoPrompts(
      s.api.state,
      PromptBlocks(revision: 1, blocks: PromptBlocks.fromJson(s.api.state).blocks.reversed.toList()).toJson(),
    );
    s.api.state = remote;
    await t.tap(find.descendant(of: _row('Tool guidance'), matching: find.byType(TRSwitch)));
    await t.pumpAndSettle();
    expect(_names(t).first, 'Project guidance');
    expect(find.text(l.promptConflict), findsOneWidget);
    expect(s.api.state, remote);
    await _drainToasts(t);
  });

  testWidgets('reset all needs consent, restores built-ins and keeps custom blocks last', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    await _tap(t, find.text(l.promptResetAll));
    await _tap(t, find.text(l.commonCancel));
    expect(s.api.writes, isEmpty);
    await _tap(t, find.text(l.promptResetAll));
    await _tap(t, find.widgetWithText(TRButton, l.promptResetAction));
    final sent = s.api.writes.single.blocks;
    expect(sent.first.id, 'base');
    expect(sent.last.id, demoCustomPrompt);
    expect(sent.where((b) => !b.custom).every((b) => b.enabled && b.toJson()['content'] == null), isTrue);
    expect(find.textContaining(l.promptEdited), findsNothing);
    expect(_names(t).last, 'Reply format');
  });

  test('reset orders unknown built-ins after known ones and before custom blocks', () {
    PromptBlock block(String id, [String kind = 'dynamic']) => PromptBlock(
      id: id,
      kind: kind,
      content: 'edited',
      defaultContent: kind == 'custom' ? null : 'default',
    );
    final reset = resetPromptBlocks([
      block('b', 'custom'),
      block('future'),
      block('project'),
      block('a', 'custom'),
      block('base', 'fixed'),
    ]);
    expect(reset.map((b) => b.id), ['base', 'project', 'future', 'b', 'a']);
    expect(reset.map((b) => b.content), ['default', 'default', 'default', 'edited', 'edited']);
  });

  testWidgets('unknown future blocks stay usable', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    (session.api.state['blocks'] as List).add({
      'id': 'telemetry',
      'kind': 'computed',
      'name': null,
      'enabled': true,
      'content': '{{sample}}',
      'default_content': '{{sample}}',
      'default_changed': false,
      'variables': ['sample'],
    });
    await _open(t, '/settings/developer/prompts/system', session: session);
    expect(find.text('computed · When the feature is in use'), findsOneWidget);
    await _tap(t, find.text('telemetry'));
    expect(_text(t), '{{sample}}');
    expect(find.text('sample'), findsOneWidget);
  });

  testWidgets('editing saves text once, null when equal to the default, and compares', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system/base');
    expect(find.text(l.promptCompare), findsOneWidget);
    expect(find.text(l.promptNotice('base')), findsOneWidget);
    expect(_save(t), isNull);
    await _tap(t, find.text(l.promptCompare));
    final diff = t.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code;
    expect(diff, contains('\n-- Do not inspect private data'));
    expect(diff, contains('\n+- Do not inspect private data'));
    await _tap(t, find.text(l.promptRestore));
    expect(find.text(l.promptCompare), findsNothing);
    expect(s.api.writes, isEmpty);
    await t.tap(_editor);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyS);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(s.api.writes.single.blocks.first.toJson()['content'], isNull);
    expect(s.api.writes.single.blocks, hasLength(14));
    expect(_save(t), isNull);
    await _drainToasts(t);
  });

  testWidgets('a conflicting save keeps the draft and explains it', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system/notes');
    s.api.state['revision'] = 9;
    await t.enterText(_editor, 'local draft');
    await t.pumpAndSettle();
    _save(t)!();
    await t.pumpAndSettle();
    expect(find.text(l.draftConflict), findsOneWidget);
    expect(_text(t), 'local draft');
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    expect(find.text(l.discardChanges), findsOneWidget);
    await _tap(t, find.text(l.commonCancel));
    expect(_text(t), 'local draft');
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    await _tap(t, find.text(l.commonDiscard));
    expect(find.byType(PromptEditor), findsNothing);
  });

  testWidgets('variables replace the selection and keep the caret after them', (t) async {
    await _open(t, '/settings/developer/prompts/system/project');
    final field = t.widget<EditableText>(_editor);
    field.controller.value = const TextEditingValue(
      text: 'in FOLDER now',
      selection: TextSelection(baseOffset: 3, extentOffset: 9),
    );
    await t.pumpAndSettle();
    await _tap(t, find.text('Project folder'));
    expect(_text(t), 'in {{project_path}} now');
    expect(field.controller.selection, const TextSelection.collapsed(offset: 19));
    expect(field.focusNode.hasFocus, isTrue);
  });

  testWidgets('dropping project instructions needs consent', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system/project');
    await t.enterText(_editor, 'Project: {{project_name}}');
    await t.pumpAndSettle();
    _save(t)!();
    await t.pumpAndSettle();
    expect(find.text(l.promptDropWarning), findsOneWidget);
    await _tap(t, find.text(l.commonCancel));
    expect(s.api.writes, isEmpty);
    _save(t)!();
    await t.pumpAndSettle();
    await _tap(t, find.text(l.promptDropAction));
    expect(s.api.writes.single.blocks.last.content, 'Project: {{project_name}}');
    // The saved template has no instructions to lose any more.
    await t.enterText(_editor, 'Folder: {{project_path}}');
    await t.pumpAndSettle();
    _save(t)!();
    await t.pumpAndSettle();
    expect(find.text(l.promptDropWarning), findsNothing);
    expect(s.api.writes, hasLength(2));
    await _drainToasts(t);
  });

  testWidgets('a changed default is announced beside the comparison', (t) async {
    await _open(t, '/settings/developer/prompts/system/skills');
    expect(find.text(l.promptDefaultChanged), findsOneWidget);
    expect(find.text(l.promptCompare), findsOneWidget);
  });

  testWidgets('custom blocks are created with a UUID and deleted after consent', (t) async {
    final s = await _open(t, '/settings/developer/prompts/system');
    await _tap(t, find.byIcon(LucideIcons.plus));
    expect(_save(t), isNull);
    expect(find.text(l.commonDefault), findsNothing);
    await t.enterText(find.byType(EditableText).first, 'x' * 129);
    await t.enterText(_editor, 'Be brief.');
    await t.pumpAndSettle();
    expect(find.text(l.promptNameLimit(128)), findsOneWidget);
    expect(_save(t), isNull);
    await t.enterText(find.byType(EditableText).first, 'Tone');
    await t.pumpAndSettle();
    _save(t)!();
    await t.pumpAndSettle();
    expect(find.byType(PromptEditor), findsNothing);
    final added = s.api.writes.single.blocks.last;
    expect(added.id, matches(RegExp(r'^[0-9a-f-]{36}$')));
    expect((added.name, added.content), ('Tone', 'Be brief.'));
    await _tap(t, find.text('Tone'));
    await _tap(t, find.text(l.commonDelete));
    await _tap(t, find.widgetWithText(TRButton, l.commonDelete));
    expect(s.api.writes.last.blocks.map((b) => b.id), isNot(contains(added.id)));
    expect(find.text('Tone'), findsNothing);
    expect(find.byType(SystemPromptsPage), findsOneWidget);
  });

  testWidgets('text over the limit cannot be saved', (t) async {
    await _open(t, '/settings/developer/prompts/system/notes');
    await t.enterText(_editor, 'x' * (PromptBlock.contentLimit + 1));
    await t.pumpAndSettle();
    expect(find.textContaining(l.promptContentLimit(PromptBlock.contentLimit)), findsOneWidget);
    expect(_save(t), isNull);
  });

  const groups = '/settings/developer/prompts';
  List<String> labels(WidgetTester t) => [
    for (final row in t.widgetList<TRNavigationRow>(find.byType(TRNavigationRow))) (row.label as Text).data!,
  ];

  testWidgets('the first level lists only groups, editable before view only', (t) async {
    await _open(t, groups);
    expect(labels(t), [
      l.promptSystem,
      for (final id in ['compaction', 'goal', 'continuation', 'background', 'attachments'])
        l.promptReferenceGroup(id),
    ]);
    final editable = t.getTopLeft(find.text(l.promptEditable)).dy;
    final readOnly = t.getTopLeft(find.text(l.commonReadOnly)).dy;
    expect(t.getTopLeft(find.text(l.promptSystem)).dy, inExclusiveRange(editable, readOnly));
    expect(t.getTopLeft(find.text(l.promptReferenceGroup('compaction'))).dy, greaterThan(readOnly));
    expect(find.text(l.promptReferenceGroupHint('goal')), findsOneWidget);
    expect(find.byType(TRSwitch), findsNothing);
    expect(find.byIcon(LucideIcons.plus), findsNothing);
    expect(find.text(l.promptResetAll), findsNothing);
  });

  testWidgets('a view-only group lists its prompts in order and copies one exactly', (t) async {
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final s = await _open(t, groups);
    await _tap(t, find.text(l.promptReferenceGroup('compaction')));
    expect(labels(t), [
      'Summary rules',
      'Partial summary',
      'First summary',
      'Summary update',
      'Current task',
      'What to preserve',
      'Summary length',
      'Earlier summary',
      'Summary handoff',
    ]);
    expect(find.textContaining('View only.'), findsOneWidget);
    expect(find.byType(TRSwitch), findsNothing);
    expect(find.byIcon(LucideIcons.plus), findsNothing);
    await _tap(t, find.text('Summary handoff'));
    final text = PromptBlocks.fromJson(s.api.state).references.first.prompts.last.content;
    expect(find.text(text), findsOneWidget);
    expect(find.text('When the chat continues after compaction'), findsOneWidget);
    expect(find.text(l.promptReferenceValues('{{ }}')), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave), findsNothing);
    for (final absent in [l.promptVariables, l.commonDefault]) {
      expect(find.text(absent), findsNothing);
    }
    expect(find.byType(TRSwitch), findsNothing);
    expect(find.byType(TRTextField), findsNothing);
    await _tap(t, find.byIcon(LucideIcons.copy));
    expect(copied, text);
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    expect(find.byType(PromptGroupPage), findsOneWidget);
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    expect(find.byType(PromptsPage), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('a group with one prompt keeps the same depth', (t) async {
    await _open(t, '$groups/continuation/resume');
    expect(find.textContaining('Resume the interrupted task'), findsOneWidget);
    expect(find.text(l.promptReferenceValues('{{ }}')), findsNothing);
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    expect(labels(t), ['Resume the task']);
  });

  testWidgets('unknown addresses report a missing prompt', (t) async {
    for (final path in ['nothing', 'nothing/main', 'goal/resume', 'system/nothing']) {
      await _open(t, '$groups/$path');
      expect(find.text(l.promptMissing), findsOneWidget, reason: path);
      expect(find.byIcon(LucideIcons.copy), findsNothing);
      expect(find.byType(TRNavigationRow), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('unknown groups and prompts from a newer server stay readable', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.api.state['references'] = [
      {
        'id': 'planning',
        'prompts': [
          {'id': 'outline', 'content': 'Plan first.'},
        ],
      },
      {'id': 'empty', 'prompts': []},
    ];
    await _open(t, groups, session: session);
    expect(labels(t), [l.promptSystem, 'planning']);
    expect(find.text('Used by another Unum feature.'), findsOneWidget);
    await _tap(t, find.text('planning'));
    await _tap(t, find.text('outline'));
    expect(find.text('Plan first.'), findsOneWidget);
  });

  testWidgets('a server without references still offers system prompts', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    session.api.state.remove('references');
    await _open(t, groups, session: session);
    expect(labels(t), [l.promptSystem]);
    expect(find.text(l.commonReadOnly), findsNothing);
    await _tap(t, find.text(l.promptSystem));
    expect(_names(t), hasLength(14));
    expect(find.text(l.promptResetAll), findsOneWidget);
  });

  testWidgets('each level follows changes from another device', (t) async {
    void emit(_Session s, int version) => s.activity.accept({
      'type': version == 0 ? 'snapshot' : 'resources_changed',
      'activities': [],
      'resources': {
        'instance_id': 'test',
        'projects': 0,
        'conversations': 0,
        'collections': {'prompts': version},
      },
    });
    for (final (path, before, after) in [
      (groups, 'Goal prompts', 'later'),
      ('$groups/goal', 'Goal text', 'later'),
      ('$groups/goal/continue', 'The goal is still active', 'Changed text'),
    ]) {
      final session = _Session();
      addTearDown(session.dispose);
      emit(session, 0);
      await _open(t, path, session: session);
      expect(find.textContaining(before), findsOneWidget, reason: path);
      session.api.state = {
        ...session.api.state,
        'references': [
          {
            'id': path == groups ? 'later' : 'goal',
            'prompts': [
              {'id': path == '$groups/goal' ? 'later' : 'continue', 'content': 'Changed text'},
            ],
          },
        ],
      };
      emit(session, 1);
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.textContaining(before), findsNothing, reason: path);
      expect(find.text(after), findsOneWidget, reason: path);
      await t.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('saving never sends references and keeps their groups', (t) async {
    final s = await _open(t, '$groups/system');
    await _tap(t, find.descendant(of: _row('Tool guidance'), matching: find.byType(TRSwitch)));
    await _tap(t, find.text('Notes'));
    await t.enterText(_editor, 'changed');
    await t.pumpAndSettle();
    _save(t)!();
    await t.pumpAndSettle();
    expect(s.api.writes, hasLength(2));
    for (final write in s.api.writes) {
      expect(write.toJson().keys, ['revision', 'blocks']);
    }
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    await _tap(t, find.byIcon(LucideIcons.arrowLeft));
    expect(labels(t), hasLength(6));
    await _drainToasts(t);
  });

  test('every known reference is named in each language', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final g in PromptBlocks.fromJson(demoPrompts()).references) {
        expect(l.promptReferenceGroup(g.id), isNot(g.id));
        expect(l.promptReferenceGroupHint(g.id), isNot(l.promptReferenceGroupHint('unknown')));
        for (final p in g.prompts) {
          final key = '${g.id}_${p.id}';
          expect(l.promptReferenceName(key, p.id), isNot(p.id));
          expect(l.promptReferenceUse(key), isNot(l.promptReferenceUse('unknown')), reason: key);
        }
      }
    }
  });

  test('every built-in and its variables are named in each language', () {
    final blocks = PromptBlocks.fromJson(demoPrompts()).blocks.where((b) => !b.custom);
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      for (final b in blocks) {
        expect(l.promptBlockName(b.id), isNot(b.id));
        if (b.kind == 'dynamic') expect(l.promptCondition(b.id), isNot(l.promptCondition('unknown')));
        for (final v in b.variables) {
          expect(l.promptVariable(v), isNot(v));
        }
      }
    }
  });

  test('comparison keeps shared lines and marks both sides', () {
    expect(comparePrompts('a\nb\nc\nd', 'a\nx\nc\ny\nd'), ' a\n-b\n+x\n c\n+y\n d');
    expect(comparePrompts('same', 'same'), ' same');
  });
}
