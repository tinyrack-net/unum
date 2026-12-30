import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/browser_page.dart';
import 'package:unum_app/src/pages/mcp_editor.dart';
import 'package:unum_app/src/pages/permission_editor.dart';
import 'package:unum_app/src/pages/schedules_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

/// The header Save follows a comparison with the saved values, so undoing an
/// edit by hand turns it off again.
void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  Future<DemoSession> open(WidgetTester t, String scenario, Widget Function(DemoSession) page) async {
    await t.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = Scenario.find(scenario)!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: page(session)),
      ),
    );
    await t.pumpAndSettle();
    return session;
  }

  Editing header(WidgetTester t) => t.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing;
  bool canSave(WidgetTester t) => header(t).save != null;

  Finder field(String label) => find.byWidgetPredicate((w) => w is TRTextField && w.label == label);
  Future<void> type(WidgetTester t, Finder target, String text) async {
    await t.enterText(target, text);
    await t.pumpAndSettle();
  }

  Future<void> choose(WidgetTester t, String label, String value) async {
    final select = find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == label);
    t.widget<TRSelect<String>>(select).onValueChange!(value);
    await t.pumpAndSettle();
  }

  Widget schedule(DemoSession s, ScheduleEditor editor) =>
      SchedulesPage(session: s, id: s.backend.fixtures.tasks.first['id'] as String, editor: editor);

  testWidgets('browser profile: restoring both fields turns Save off', (t) async {
    await open(t, 'browser.work', (s) => BrowserSettings(session: s, profile: 'research'));
    final name = t.widget<TRTextField>(field(l.commonName)).controller!.text;
    final description = t.widget<TRTextField>(field(l.browserDescription)).controller!.text;
    expect(canSave(t), isFalse);
    await type(t, field(l.commonName), 'Renamed');
    expect(canSave(t), isTrue);
    await type(t, field(l.commonName), ' $name ');
    expect(canSave(t), isFalse, reason: 'outer spaces are not saved');
    await type(t, field(l.browserDescription), 'Changed');
    expect(canSave(t), isTrue);
    await type(t, field(l.commonName), '');
    expect(canSave(t), isFalse, reason: 'a name is required');
    await type(t, field(l.commonName), name);
    await type(t, field(l.browserDescription), description);
    expect(canSave(t), isFalse);
  });

  testWidgets('new browser profile: Add needs a valid name', (t) async {
    await open(t, 'browser.work', (s) => BrowserSettings(session: s, creating: true));
    expect(header(t).saveIcon, LucideIcons.plus);
    expect(canSave(t), isFalse);
    await type(t, field(l.browserDescription), 'Only a description');
    expect(canSave(t), isFalse);
    await type(t, field(l.commonName), 'Fresh profile');
    expect(canSave(t), isTrue);
    await type(t, field(l.commonName), '');
    expect(canSave(t), isFalse);
  });

  testWidgets('MCP: only a complete connection can be added', (t) async {
    await open(t, 'mcp.create', (s) => McpEditor(session: s));
    expect(header(t).saveIcon, LucideIcons.plus);
    expect(canSave(t), isFalse);
    await type(t, field(l.commonName), 'Example');
    expect(canSave(t), isFalse);
    await choose(t, l.mcpWhere, 'env:studio-1');
    expect(header(t).saveIcon, LucideIcons.save);
    expect(canSave(t), isFalse);
    await type(t, field(l.mcpCommand), 'node');
    expect(canSave(t), isTrue);
    await choose(t, l.mcpWhere, 'remote');
    expect(canSave(t), isFalse);
    await type(t, field(l.mcpPaste), 'https://example.test/mcp');
    expect(canSave(t), isTrue);
    await choose(t, l.providerAuth, 'token');
    expect(canSave(t), isFalse);
    await type(t, field(l.mcpToken), '  ');
    expect(find.text(l.mcpTokenNeeded), findsOneWidget);
    await type(t, field(l.mcpToken), 'test-only');
    expect(canSave(t), isTrue);
    await type(t, field(l.mcpHeader), 'bad header');
    expect(find.text(l.errorHeaderName), findsOneWidget);
    expect(canSave(t), isFalse);
    await choose(t, l.providerAuth, 'oauth');
    expect(canSave(t), isTrue);
  });

  testWidgets('MCP: malformed address is explained before submission', (t) async {
    await open(t, 'mcp.create', (s) => McpEditor(session: s));
    expect(find.text(l.mcpUrlNeeded), findsNothing);
    await type(t, field(l.mcpPaste), 'https://');
    expect(canSave(t), isFalse);
    expect(find.text(l.mcpUrlNeeded), findsOneWidget);
    await type(t, field(l.mcpPaste), 'https://example.test/mcp');
    expect(find.text(l.mcpUrlNeeded), findsNothing);
    expect(canSave(t), isTrue);
    await type(t, field(l.commonName), '');
    expect(canSave(t), isFalse);
  });

  testWidgets('new schedule needs a change; whitespace is not saved', (t) async {
    await open(
      t,
      'settings.scheduled-tasks.browse',
      (s) => SchedulesPage(session: s, editor: ScheduleEditor.create),
    );
    expect(header(t).saveIcon, LucideIcons.plus);
    expect(canSave(t), isFalse);
    await type(t, field(l.commonName), 'Task');
    expect(canSave(t), isFalse);
    await type(t, find.byType(TRTextarea), 'Prepare a report');
    expect(canSave(t), isTrue);
    await type(t, field(l.commonName), '   ');
    expect(canSave(t), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('schedule edit: text and choices enable Save and restoring them disables it', (t) async {
    await open(t, 'settings.scheduled-tasks.edit', (s) => schedule(s, ScheduleEditor.edit));
    expect(header(t).saveIcon, LucideIcons.save);
    expect(canSave(t), isFalse);
    // Neither the name nor the multiline field rebuilds the page by itself.
    for (final target in [field(l.commonName), find.byType(TRTextarea)]) {
      final input = find.descendant(of: target, matching: find.byType(EditableText));
      final saved = t.widget<EditableText>(input).controller.text;
      await type(t, input, '$saved changed');
      expect(canSave(t), isTrue);
      await type(t, input, saved);
      expect(canSave(t), isFalse);
    }
    final notify = t
        .widget<TRSelect<String>>(
          find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == l.scheduleNotify),
        )
        .value!;
    await choose(t, l.scheduleNotify, notify == 'never' ? 'always' : 'never');
    expect(canSave(t), isTrue);
    await choose(t, l.scheduleNotify, notify);
    expect(canSave(t), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('schedule edit: a weekly task without a day cannot be saved', (t) async {
    await open(t, 'settings.scheduled-tasks.edit', (s) {
      final row = s.backend.fixtures.tasks.first;
      final task = ScheduledTask.fromJson(row);
      row['definition'] = {
        ...task.definition,
        'trigger': {
          ...task.trigger,
          'frequency': 'weekly',
          'weekdays': [1],
        },
      };
      return schedule(s, ScheduleEditor.edit);
    });
    Future<void> day(String name) async {
      await t.tap(find.text(name));
      await t.pumpAndSettle();
    }

    expect(canSave(t), isFalse);
    await day('Mon');
    expect(canSave(t), isFalse);
    await day('Tue');
    expect(canSave(t), isTrue);
    await day('Mon');
    await day('Tue');
    expect(canSave(t), isFalse, reason: 'the order of clicks does not matter');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a duplicated schedule can be created unchanged', (t) async {
    await open(t, 'settings.scheduled-tasks.duplicate', (s) => schedule(s, ScheduleEditor.duplicate));
    expect(header(t).saveIcon, LucideIcons.plus);
    expect(canSave(t), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('permissions: returning to the saved rule turns Save off', (t) async {
    await open(
      t,
      'settings.policy',
      (s) => PermissionEditor(
        session: s,
        draft: SettingsDraft.permissions,
        fallback: 'auto',
        policy: ToolPolicy(mode: 'auto', rules: const {'*': 'ask'}, revision: 1),
        groups: const [
          PermissionGroup('env_*', 'Environments', [PermissionItem('env_exec', 'Run commands')]),
        ],
        save: (next) async => next,
      ),
    );
    expect(canSave(t), isFalse);
    final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave);
    final save = t.widget<TRIconButton>(button);
    expect(save.intent, TRIntent.primary);
    expect(save.appearance, TRAppearance.solid);
    expect(find.descendant(of: button, matching: find.byIcon(LucideIcons.save)), findsOneWidget);
    for (final value in ['deny', 'inherit']) {
      await choose(t, l.policyModeLabel, value);
      expect(canSave(t), isTrue);
      await choose(t, l.policyModeLabel, 'ask');
      expect(canSave(t), isFalse);
    }
  });
}
