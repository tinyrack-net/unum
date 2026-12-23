import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/permission_editor.dart';

import 'permission_test_helpers.dart';

void main() {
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
