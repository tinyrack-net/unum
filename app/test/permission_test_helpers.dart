import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/policy_tools.dart';

PolicyTool policyTool(String key, String group, {bool readOnly = false, String global = 'auto'}) =>
    PolicyTool.fromJson({
      'key': key,
      'group': group,
      'description': 'About $key',
      'read_only': readOnly,
      'global': global,
    });

/// The server's catalog for a fake that only stores a policy.
List<PolicyTool> policyCatalog(ToolPolicy policy, {List<McpServerInfo> servers = const []}) =>
    demoPolicyTools(policy, servers: servers).map(PolicyTool.fromJson).toList();

Future<void> pressPermission(WidgetTester t, String label) async {
  final target = find.text(label, findRichText: true).last;
  await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

TRSelect<String> permissionControl(WidgetTester t, String key) =>
    t.widget<TRSelect<String>>(find.byKey(ValueKey(key)));

Future<void> setPermission(WidgetTester t, String key, String value) async {
  final control = permissionControl(t, key);
  expect(control.enabled, isTrue);
  expect(control.items.map((i) => i.value), contains(value));
  control.onValueChange!(value);
  await t.pumpAndSettle();
  expect(permissionControl(t, key).value, value);
}

Finder permissionIcon(String label) =>
    find.byWidgetPredicate((w) => w is TRIconButton && w.label == label, description: 'icon "$label"');

/// The header's Save: a label on wide panes, an icon on compact ones.
Finder permissionSave() => find.byWidgetPredicate(
  (w) =>
      w is TRIconButton && w.label == 'Save' ||
      w is TRButton && w.child is Text && (w.child as Text).data == 'Save',
  description: 'Save',
);

bool canSavePermissions(WidgetTester t) => switch (t.widget(permissionSave())) {
  final TRIconButton button => button.onPressed != null,
  final TRButton button => button.onPressed != null,
  _ => false,
};

Future<void> savePermissions(WidgetTester t) async {
  expect(canSavePermissions(t), isTrue);
  await t.tap(permissionSave());
  await t.pumpAndSettle();
}

Future<void> searchPermissions(WidgetTester t, String query) async {
  if (find.byType(EditableText).evaluate().isEmpty) {
    await t.tap(permissionIcon('Search'));
    await t.pumpAndSettle();
  }
  await t.enterText(find.byType(EditableText), query);
  await t.pumpAndSettle();
}

/// Opens the header filter, checks the count beside [label] and picks it.
Future<void> filterPermissions(WidgetTester t, String label, {int? count}) async {
  await t.tap(find.byWidgetPredicate((w) => w is TRMenu && (w.label ?? '').startsWith('Show:')));
  await t.pumpAndSettle();
  final item = find.ancestor(of: find.text(label), matching: find.byType(TRMenuItem));
  if (count != null) expect(find.descendant(of: item, matching: find.text('$count')), findsOneWidget);
  await t.tap(item);
  await t.pumpAndSettle();
}

Future<void> leavePermissions(WidgetTester t) async {
  // The split settings sidebar has its own Back.
  await t.tap(permissionIcon('Back').last);
  await t.pumpAndSettle();
}
