import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_window.dart';

Future<void> _open(
  WidgetTester t,
  Size size,
  Future<List<String>> Function() discover,
  ValueChanged<(String, int?)?> complete,
) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TRButton(
            onPressed: () async => complete(
              await showTREditor<(String, int?)>(
                context: context,
                builder: (_) => ProviderWindowEditor(
                  initialModel: '',
                  overrides: const {'taken': 4096},
                  automatic: const {},
                  models: const {},
                  discover: discover,
                ),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('Open'));
  await t.pump();
  // Discovery can still be pending with an animated skeleton.
  await t.pump(const Duration(seconds: 1));
}

void main() {
  final tokens = find.byKey(const ValueKey('provider-window-tokens'));
  final model = find.byType(EditableText).first;
  final apply = find.widgetWithText(TRButton, 'Apply');
  final preset = find.widgetWithText(TRNavigationRow, '128K');

  testWidgets('model limit dialog keeps form and footer rails through discovery and validation', (t) async {
    final discovery = Completer<List<String>>();
    final results = <(String, int?)?>[];
    await _open(t, const Size(1000, 850), () => discovery.future, results.add);
    expect(find.byType(TRDialog), findsOneWidget);
    final choice = find.byType(TRSelect<String>);
    expect(t.widget<TRSelect<String>>(choice).loadingLabel, isNotNull);
    final loadingChoice = t.getRect(choice);
    final form = find.byType(TRSettingsForm);
    final cancel = find.widgetWithText(TRButton, 'Cancel');
    final title = find.text('Add model limit', findRichText: true);
    final loading = t.getRect(form);
    final loadingTokens = t.getRect(tokens);
    final loadingGap = t.getRect(apply).top - loading.bottom;
    discovery.complete(['alpha', 'taken']);
    await t.pumpAndSettle();
    expect(find.byType(TRSelect<String>), findsOneWidget);
    final initial = t.getRect(form);
    expect(initial, loading);
    expect(t.getRect(tokens), loadingTokens);
    expect(t.getRect(choice), loadingChoice);
    expect(loadingChoice.left, initial.left);
    expect(loadingChoice.right, initial.right);
    expect(initial.bottom - t.getRect(tokens).bottom, closeTo(loading.bottom - loadingTokens.bottom, 0.01));
    expect(t.widget<TRButton>(apply).onPressed, isNull);

    double checkLayout() {
      final body = t.getRect(form);
      final primary = t.getRect(apply);
      final secondary = t.getRect(cancel);
      expect(t.getRect(title).left, body.left);
      expect(body.top, greaterThan(t.getRect(title).bottom));
      expect(t.getRect(tokens).left, t.getRect(model).left);
      expect(t.getRect(tokens).right, t.getRect(model).right);
      expect(t.getRect(preset).top, greaterThan(t.getRect(tokens).bottom));
      expect(primary.right, body.right);
      expect(secondary.center.dy, primary.center.dy);
      expect(secondary.right, lessThan(primary.left));
      expect(primary.top, greaterThan(body.bottom));
      expect(apply.hitTestable(), findsOneWidget);
      return primary.top - body.bottom;
    }

    await t.enterText(model, 'alpha');
    await t.pumpAndSettle();
    final gap = checkLayout();
    expect(gap, closeTo(loadingGap, 0.01));
    await t.enterText(tokens, '42');
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(find.textContaining('1,024', findRichText: true), findsOneWidget);
    expect(t.getRect(form).height, greaterThan(initial.height));
    expect(checkLayout(), gap);
    expect(results, isEmpty);
    await t.tap(preset);
    await t.pumpAndSettle();
    expect(t.getRect(form), initial);
    expect(checkLayout(), gap);
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(results, [('alpha', 128000)]);
  });

  testWidgets('model limit sheet keeps search and first row anchored through empty and filtered results', (
    t,
  ) async {
    final results = <(String, int?)?>[];
    await _open(t, const Size(360, 800), () async => ['alpha', 'beta', 'gamma', 'taken'], results.add);
    await t.pumpAndSettle();
    final trigger = find.byType(TRSelect<String>);
    await t.tap(trigger);
    await t.pumpAndSettle();
    final sheet = find.byType(TRDrawer);
    expect(sheet, findsOneWidget);
    Finder inside(Finder child) => find.descendant(of: sheet, matching: child);
    final search = inside(find.byType(EditableText));
    final field = inside(find.byType(TRTextField));
    final heading = inside(find.text('Available models', findRichText: true));
    Finder row(String id) => inside(find.widgetWithText(MenuItemButton, id));
    final anchor = t.getRect(field);
    final first = t.getRect(row('alpha'));
    expect(inside(find.text('taken')), findsNothing);
    expect(anchor.top, greaterThan(t.getRect(heading).bottom));
    expect(first.left, anchor.left);
    expect(first.right, anchor.right);
    expect(first.top, greaterThan(anchor.bottom));
    final divider = t.getRect(inside(find.byType(TRSeparator)));
    expect(divider.top, greaterThan(anchor.bottom));
    expect(first.top - divider.bottom, closeTo(divider.top - anchor.bottom, 0.01));
    expect(t.getRect(row('beta')).top, greaterThanOrEqualTo(first.bottom));

    Future<void> filter(String query) async {
      await t.enterText(search, query);
      await t.pumpAndSettle();
      expect(t.getRect(field), anchor);
      expect(t.widget<EditableText>(search).focusNode.hasFocus, isTrue);
    }

    await filter('taken');
    expect(inside(find.byType(MenuItemButton)), findsNothing);
    expect(t.getRect(inside(find.text('No results'))).top, greaterThan(anchor.bottom));
    await filter('GAM');
    expect(inside(find.byType(MenuItemButton)), findsOneWidget);
    expect(t.getRect(row('gamma')), first);
    await t.tap(row('gamma'));
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(t.widget<EditableText>(model).controller.text, 'gamma');
    expect(results, isEmpty);
    await t.tap(preset);
    await t.pumpAndSettle();
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(results, [('gamma', 128000)]);
  });
}
