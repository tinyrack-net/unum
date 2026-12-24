import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/session.dart';

void main() {
  final provider = LlmProviderView.fromJson({
    'id': 'demo',
    'name': 'Demo',
    'preset': 'custom',
    'base_url': 'https://example.com',
    'key_source': 'none',
    'header_names': [],
    'model': 'demo-model',
    'model_overrides': {
      'demo-model': {'context_window': 128000},
    },
    'automatic_windows': {
      'demo-model': {'window': 200000, 'window_source': 'known'},
    },
  });
  test('omitting, clearing and replacing provider limits are distinct', () {
    Map<String, dynamic> body([Map<String, int>? values]) =>
        PutLlmProvider(name: 'Demo', preset: 'custom', model: 'demo-model', modelOverrides: values).toJson();
    expect(body(), isNot(contains('model_overrides')));
    expect(body({})['model_overrides'], isEmpty);
    expect(body(provider.modelOverrides)['model_overrides'], {
      'demo-model': {'context_window': 128000},
    });
  });
  testWidgets('provider limits stay local until the provider is saved', (tester) async {
    final session = DemoSession('model.edit', '/', AppStage.ready);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TRButton(
              onPressed: () => showTREditor<LlmProviders>(
                context: context,
                builder: (_) => ProviderDialog(session: session, presets: const [], provider: provider),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> press(String text) async {
      final target = find.text(text, findRichText: true).last;
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await press('Open');
    expect(find.text('Add model limit'), findsNothing);
    await press('Model context windows');
    await press('128,000 tokens');
    expect(find.textContaining('Automatic: 200,000 tokens', findRichText: true), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('provider-window-tokens')), '1023');
    await press('Apply');
    expect(find.textContaining('100,000,000', findRichText: true), findsOneWidget);
    await press('1M');
    await press('Apply');
    await press('1,000,000 tokens');
    await press('Reset to automatic');
    expect(find.text('1,000,000 tokens'), findsNothing);
    await press('Add model limit');
    await press('200K');
    await press('Apply');
    expect(find.text('200,000 tokens', findRichText: true), findsOneWidget);
    expect(provider.modelOverrides, {'demo-model': 128000});
  });

  testWidgets('a model thinking level can be added, changed and cleared before saving', (tester) async {
    final session = DemoSession('model.edit', '/', AppStage.ready);
    session.backend.resources['/api/settings/providers/demo/options'] = {
      'efforts': ['low', 'high'],
      'default_effort': null,
    };
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TRButton(
              onPressed: () => showTREditor<LlmProviders>(
                context: context,
                builder: (_) => ProviderDialog(session: session, presets: const [], provider: provider),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> press(String text) async {
      final target = find.text(text, findRichText: true).last;
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await press('Open');
    await press('Thinking level by model');
    await press('Add thinking level');
    await press('Auto');
    await press('High');
    await press('Apply');
    expect(find.text('High', findRichText: true), findsOneWidget);
    await press('High');
    await press('High');
    await press('Auto');
    await press('Apply');
    expect(find.text('High', findRichText: true), findsNothing);
    expect(provider.modelEfforts, isEmpty);
  });
}
