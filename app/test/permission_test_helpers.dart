import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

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

Future<void> reviewPermissions(WidgetTester t, int count) async {
  await pressPermission(t, 'Apply ($count)');
  expect(find.text('Apply permission changes?'), findsOneWidget);
}
