import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/permission_editor.dart';

import 'capture_fonts.dart';
import 'permission_test_helpers.dart';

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
      Widget page(bool loading) => MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: PermissionEditor(
            key: ValueKey(loading),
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
      final search = t.getRect(find.byType(EditableText));
      await t.pumpWidget(page(false));
      await t.pumpAndSettle();
      expect(t.getRect(find.byKey(const ValueKey('*'))), original);
      expect(t.getRect(find.byType(EditableText)), search);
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
      await pressPermission(t, 'All 2');
      await pressPermission(t, 'Denied 1');
      expect(find.byKey(const ValueKey('env_list')), findsNothing);
      expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
      await t.enterText(find.byType(EditableText), 'missing');
      await t.pumpAndSettle();
      final l = t.element(find.byType(PermissionEditor)).l10n;
      await pressPermission(t, l.viewerNoMatches);
      expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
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
    await t.enterText(find.byType(EditableText), 'review');
    await t.pumpAndSettle();
    await pressPermission(t, 'Set results (2)');
    await pressPermission(t, 'Read and write');
    await reviewPermissions(t, 2);
    await pressPermission(t, 'Apply');
    expect(find.textContaining('Offline'), findsOneWidget);
    expect(writes.single.rules, {...initial, 'skill:review': 'auto', 'skill:audit': 'ask'});
    await reviewPermissions(t, 2);
    await pressPermission(t, 'Apply');
    expect(writes, hasLength(2));
    expect(writes.last.toJson(), writes.first.toJson());
    expect(find.textContaining('Offline'), findsNothing);
    expect(find.text('Apply (2)'), findsNothing);
  });
}
