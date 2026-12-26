import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/permission_editor.dart';
import 'package:unum_app/src/session.dart';

import 'capture_fonts.dart';
import 'permission_test_helpers.dart';

class _Session implements AppSession {
  @override
  final settingsExits = SettingsExits();

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _editor(
  Future<ToolPolicy> Function(ToolPolicy) save, {
  Map<String, String> rules = const {},
  double scale = 1,
}) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: child!,
  ),
  home: Scaffold(
    body: PermissionEditor(
      session: _Session(),
      draft: SettingsDraft.permissions,
      skills: false,
      fallback: 'inherit',
      policy: ToolPolicy(mode: 'auto', rules: rules, revision: 1),
      groups: const [
        PermissionGroup('env_*', 'Environments', [
          PermissionItem('env_exec', 'Run commands'),
          PermissionItem('env_list', 'List workspaces'),
        ]),
        PermissionGroup('file_*', 'Files', [PermissionItem('file_list', 'List files')]),
      ],
      save: save,
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final skills in [false, true]) {
    for (final profile in [false, true]) {
      testWidgets('one expansion exposes every permission (skills=$skills, profile=$profile)', (t) async {
        final group = skills ? 'skill:user:*' : 'browser_*';
        final items = [
          for (var i = 0; i < 12; i++) PermissionItem(skills ? 'skill:user:$i' : 'browser_$i', 'Item $i'),
        ];
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light(),
            home: Scaffold(
              body: PermissionEditor(
                session: _Session(),
                draft: SettingsDraft.permissions,
                skills: skills,
                profile: profile,
                fallback: 'inherit',
                policy: ToolPolicy(mode: 'smart', rules: {}),
                groups: [PermissionGroup(group, 'Group', items)],
                save: (next) async => next,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        await pressPermission(t, 'Group');
        for (final item in items) {
          expect(find.byKey(ValueKey(item.key)), findsOneWidget);
        }
        await pressPermission(t, 'Item 11');
        final l = t.element(find.byType(PermissionEditor)).l10n;
        await pressPermission(t, skills ? l.permOff : l.permDeny);
        expect(permissionControl(t, items.last.key).value, 'deny');
      });
    }
  }
  for (final width in [390.0, 1280.0]) {
    testWidgets('permission rows retain their rails, labels activate the choice at $width', (t) async {
      await t.binding.setSurfaceSize(Size(width, 1300));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final policy = ToolPolicy(mode: 'smart', rules: {});
      final session = _Session();
      Widget page(bool loading) => MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: PermissionEditor(
            session: session,
            draft: SettingsDraft.permissions,
            loading: loading,
            skills: false,
            fallback: 'inherit',
            policy: policy,
            groups: const [
              PermissionGroup('env_*', 'Environments', [
                PermissionItem('env_exec', 'Run commands'),
                PermissionItem('env_list', 'List workspaces'),
              ]),
            ],
            save: (next) async => next,
          ),
        ),
      );
      await t.pumpWidget(page(true));
      final original = t.getRect(find.byKey(const ValueKey('*')));
      final search = t.getRect(permissionIcon('Search'));
      final group = t.getRect(find.text('Environments'));
      await t.pumpWidget(page(false));
      await t.pumpAndSettle();
      expect(t.getRect(find.byKey(const ValueKey('*'))), original);
      expect(t.getRect(permissionIcon('Search')), search);
      expect(t.getRect(find.text('Environments')), group);
      await pressPermission(t, 'Environments');
      final rows = [
        for (final k in ['env_*', 'env_exec', 'env_list']) t.getRect(find.byKey(ValueKey(k))),
      ];
      final frame = t.getRect(find.byKey(const ValueKey('group:env_*')));
      final label = t.getRect(find.text('Environments'));
      for (final row in rows) {
        expect(row.left, frame.left);
        expect(row.right, frame.right);
        expect(label.left, greaterThan(row.left));
      }
      expect(t.getRect(find.text('Run commands')).left, label.left);
      expect(rows[1].left, rows[0].left);
      expect(rows[1].right, rows[0].right);
      expect(rows[2].width, rows[1].width);
      expect(rows[2].height, closeTo(rows[1].height, .01));
      expect(find.text('env_exec'), findsNothing);
      expect(rows[1].height, 48);
      expect(t.getRect(find.text('Run commands')).left, t.getRect(find.text('List workspaces')).left);
      expect(permissionControl(t, 'env_exec').inlineValue, isTrue);
      await pressPermission(t, 'Run commands');
      expect(find.text('env_exec'), findsOneWidget);
      await pressPermission(t, 'Deny');
      expect(permissionControl(t, 'env_exec').value, 'deny');
      await filterPermissions(t, 'Denied', count: 1);
      expect(find.byType(TRDisclosureRow), findsNothing);
      expect(find.text('Denied · 1 result'), findsOneWidget);
      expect(find.byKey(const ValueKey('env_list')), findsNothing);
      expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
      await searchPermissions(t, 'missing');
      final l = t.element(find.byType(PermissionEditor)).l10n;
      await pressPermission(t, l.viewerNoMatches);
      expect(find.byType(EditableText), findsNothing);
      expect(permissionControl(t, 'env_exec').value, 'deny');
      expect(find.byKey(const ValueKey('env_list')), findsOneWidget);
      final clear = find.widgetWithText(TRNavigationRow, l.permClear);
      expect(t.widget<TRNavigationRow>(clear).disclosure, isFalse);
      await pressPermission(t, l.permClear);
      expect(permissionControl(t, 'env_exec').value, 'inherit');
    });
  }

  testWidgets('filtered bulk writes only matching keys and retains the draft for retry', (t) async {
    const initial = {'*': 'deny', 'skill:*': 'deny', 'skill:other': 'ask'};
    final writes = <ToolPolicy>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: PermissionEditor(
            session: _Session(),
            draft: SettingsDraft.permissions,
            skills: true,
            fallback: 'auto',
            policy: ToolPolicy(mode: 'ask', rules: initial, revision: 4),
            groups: const [
              PermissionGroup('skill:user:*', 'User', [
                PermissionItem('skill:review', 'Review'),
                PermissionItem('skill:other', 'Other'),
              ]),
              PermissionGroup('skill:system:*', 'System', [
                PermissionItem('skill:audit', 'Review system', readOnly: true),
              ]),
            ],
            save: (next) async {
              writes.add(next);
              if (writes.length == 1) throw const ApiException(503, 'Offline');
              return ToolPolicy(mode: next.mode, rules: next.rules, revision: 5);
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await searchPermissions(t, 'review');
    expect(find.text('2 results'), findsOneWidget);
    await pressPermission(t, 'Set 2 results');
    await pressPermission(t, 'Read and write');
    expect(writes, isEmpty);
    await savePermissions(t);
    expect(find.textContaining('Offline'), findsOneWidget);
    expect(writes.single.rules, {...initial, 'skill:review': 'auto', 'skill:audit': 'ask'});
    expect(permissionControl(t, 'skill:review').value, 'auto');
    await savePermissions(t);
    expect(writes, hasLength(2));
    expect(writes.last.toJson(), writes.first.toJson());
    expect(find.textContaining('Offline'), findsNothing);
    expect(canSavePermissions(t), isFalse);
  });

  testWidgets('an edited row stays until the query or filter changes', (t) async {
    await t.pumpWidget(_editor((next) async => next, rules: {'env_exec': 'deny', 'file_*': 'ask'}));
    await t.pumpAndSettle();
    expect(find.text('Deny 1', findRichText: true), findsOneWidget);
    expect(find.text('Default: Ask first', findRichText: true), findsOneWidget);
    await filterPermissions(t, 'Exceptions', count: 2);
    // A group's own default is an exception too.
    expect(permissionControl(t, 'file_*').value, 'ask');
    expect(find.byKey(const ValueKey('file_list')), findsNothing);
    await filterPermissions(t, 'Denied', count: 1);
    await setPermission(t, 'env_exec', 'inherit');
    expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
    await savePermissions(t);
    expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
    await pressPermission(t, 'Clear filter');
    expect(find.byType(TRDisclosureRow), findsNWidgets(2));
    await filterPermissions(t, 'Denied', count: 0);
    expect(find.byKey(const ValueKey('env_exec')), findsNothing);
  });

  testWidgets('Save stays reachable while searching at 390 px and reports progress', (t) async {
    // The header reads the window, not just its constraints.
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final pending = Completer<ToolPolicy>();
    final writes = <ToolPolicy>[];
    await t.pumpWidget(
      _editor((next) {
        writes.add(next);
        return pending.future;
      }),
    );
    await t.pumpAndSettle();
    await searchPermissions(t, 'env_exec');
    expect(t.widget<TRIconButton>(permissionSave()).onPressed, isNull);
    await setPermission(t, 'env_exec', 'deny');
    expect(find.byType(EditableText), findsOneWidget);
    expect(permissionSave().hitTestable(), findsOneWidget);
    expect(t.getRect(permissionSave()).right, lessThanOrEqualTo(390));
    await t.showKeyboard(find.byType(EditableText));
    await t.sendKeyDownEvent(LogicalKeyboardKey.control);
    await t.sendKeyEvent(LogicalKeyboardKey.keyS);
    await t.sendKeyUpEvent(LogicalKeyboardKey.control);
    await t.pump();
    expect(writes.single.rules, {'env_exec': 'deny'});
    expect(t.widget<TRIconButton>(permissionSave()).loading, isTrue);
    expect(permissionControl(t, 'env_exec').enabled, isFalse);
    await t.tap(permissionSave(), warnIfMissed: false);
    await t.pump();
    expect(writes, hasLength(1));
    pending.complete(writes.single);
    await t.pumpAndSettle();
    expect(canSavePermissions(t), isFalse);
    expect(find.byType(EditableText), findsOneWidget);
  });

  testWidgets('narrow and enlarged layouts keep every state on screen', (t) async {
    // The header reads the window, not just its constraints.
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 700);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      _editor(
        (next) async => next,
        rules: {'env_exec': 'deny', 'env_list': 'ask', 'env_*': 'auto'},
        scale: 2,
      ),
    );
    await t.pumpAndSettle();
    await filterPermissions(t, 'Exceptions', count: 3);
    expect(find.text('Clear filter'), findsOneWidget);
    await searchPermissions(t, 'list');
    await setPermission(t, 'env_list', 'deny');
    expect(permissionSave().hitTestable(), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
