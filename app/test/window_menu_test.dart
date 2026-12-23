import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:unum_app/src/device/window_menu.dart';
import 'package:unum_app/src/l10n/localization.dart';

Widget app({bool maximized = false, List<String>? events, TextEditingController? field}) => MaterialApp(
  localizationsDelegates: appDelegates,
  home: Scaffold(
    body: Column(
      children: [
        Builder(
          builder: (context) => TextFieldTapRegion(
            child: MenuBar(
              children: windowMenus(
                context,
                onMinimize: () => events?.add('minimize'),
                onToggle: () => events?.add('toggle'),
                onClose: () => events?.add('close'),
                maximized: maximized,
              ),
            ),
          ),
        ),
        TextField(controller: field),
      ],
    ),
  ),
);

Future<void> choose(WidgetTester t, String menu, String item) async {
  await t.tap(find.text(menu));
  await t.pumpAndSettle();
  await t.tap(find.text(item));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('window actions and normal close', (t) async {
    final events = <String>[];
    await t.pumpWidget(app(events: events));
    for (final label in ['File', 'Edit', 'View', 'Window', 'Help']) {
      expect(find.text(label), findsOneWidget);
    }
    await choose(t, 'Window', 'Minimize');
    await choose(t, 'Window', 'Maximize');
    await t.pumpWidget(app(events: events, maximized: true));
    await choose(t, 'Window', 'Restore');
    await choose(t, 'File', 'Close');
    expect(events, ['minimize', 'toggle', 'toggle', 'close']);
  });
  testWidgets('edit commands act on the original field', (t) async {
    final field = TextEditingController(text: 'Hello');
    addTearDown(field.dispose);
    await t.pumpWidget(app(field: field));
    await t.tap(find.byType(TextField));
    await t.pumpAndSettle();
    await choose(t, 'Edit', 'Select all');
    expect(field.selection, const TextSelection(baseOffset: 0, extentOffset: 5));
    await choose(t, 'Edit', 'Cut');
    expect(field.text, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
