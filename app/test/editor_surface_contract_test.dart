import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/pages/provider_models.dart';

import 'support/connections.dart';
import 'support/providers.dart';

void main() {
  final apply = headerAction('Apply');

  Future<void> open(WidgetTester t, Size size, ConnectionServer server, List<ModelTuning?> results) async {
    final session = ConnectionSession(server);
    addTearDown(session.queries.dispose);
    await show(
      t,
      Builder(
        builder: (context) => TRButton(
          onPressed: () async => results.add(
            await Navigator.of(context).push<ModelTuning>(
              MaterialPageRoute(
                builder: (_) => Scaffold(
                  body: ModelTuningEditor(
                    session: session,
                    provider: provider('p'),
                    windows: const {'taken': 4096},
                    inputs: const {},
                    outputs: const {},
                    efforts: const {},
                  ),
                ),
              ),
            ),
          ),
          child: const Text('Open'),
        ),
      ),
      size: size,
    );
    await t.tap(find.text('Open'));
    await t.pump();
    // Discovery can still be pending with an animated skeleton.
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('model settings page keeps its rails through discovery and validation', (t) async {
    final results = <ModelTuning?>[];
    final server = ConnectionServer()..models = ['alpha', 'taken'];
    await open(t, const Size(1000, 850), server, results);
    await t.pumpAndSettle();
    final form = find.byType(TRSettingsForm);
    double checkLayout() {
      final body = t.getRect(form);
      final primary = t.getRect(apply);
      final back = t.getRect(headerAction('Back'));
      expect(t.getRect(modelSelect).left, body.left);
      expect(t.getRect(modelSelect).right, body.right);
      expect(primary.bottom, lessThan(body.top));
      expect(back.center.dy, primary.center.dy);
      expect(back.right, lessThan(primary.left));
      return body.top - primary.bottom;
    }

    final gap = checkLayout();
    expect(t.widget<TRIconButton>(apply).onPressed, isNull);
    t.widget<TRSelect<String>>(modelSelect).onValueChange!('alpha');
    await t.pumpAndSettle();
    expect(checkLayout(), gap);
    t.widget<TRSelect<int>>(find.byKey(const ValueKey('provider-window'))).onValueChange!(128000);
    await t.pumpAndSettle();
    expect(checkLayout(), gap);
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(results, [(model: 'alpha', window: 128000, input: null, output: null, effort: null)]);
  });

  testWidgets('the model sheet keeps search anchored and manual entry last through every filter', (t) async {
    final server = ConnectionServer()..models = ['alpha', 'beta', 'gamma', 'taken'];
    await open(t, const Size(360, 800), server, []);
    await t.pumpAndSettle();
    await t.tap(modelSelect);
    await t.pumpAndSettle();
    final sheet = find.byType(TRDrawer);
    Finder inside(Finder child) => find.descendant(of: sheet, matching: child);
    final search = inside(find.byType(EditableText)), rows = inside(find.byType(MenuItemButton));
    final anchor = t.getRect(inside(find.byType(TRTextField)));
    final first = t.getRect(rows.first);
    expect(rows, findsNWidgets(4));
    expect(first.left, anchor.left);
    expect(first.right, anchor.right);
    for (final (query, count) in [('taken', 1), ('GAM', 2)]) {
      await t.enterText(search, query);
      await t.pumpAndSettle();
      expect(t.getRect(inside(find.byType(TRTextField))), anchor);
      expect(rows, findsNWidgets(count));
      expect(
        find.descendant(of: rows.last, matching: find.text('Enter a model not in the list')),
        findsOneWidget,
      );
    }
    await t.tap(rows.first);
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(t.widget<TRSelect<String>>(modelSelect).value, 'gamma');
  });
}
