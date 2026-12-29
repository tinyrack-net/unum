import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'support/connections.dart';

const _check = 'POST /api/llm/connections/check';
const _patch = 'PATCH /api/settings/providers/p';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  testWidgets('model settings are chosen from the list and saved with the provider', (t) async {
    final server = await openProvider(
      t,
      presetProvider(
        extra: {
          'model_efforts': {'beta': 'low'},
          'automatic_windows': {
            'alpha': {'window': 200000, 'window_source': 'known'},
          },
        },
      ),
    );
    await t.tap(find.byKey(const ValueKey('provider-add-model')));
    await t.pumpAndSettle();
    TRButton apply() => t.widget<TRButton>(find.widgetWithText(TRButton, 'Apply'));
    final models = t.widget<TRSelect<String>>(modelSelect);
    expect(models.items.map((i) => i.label), ['alpha', 'Enter a model not in the list']);
    expect(apply().onPressed, isNull);
    models.onValueChange!('alpha');
    await t.pumpAndSettle();
    expect(find.textContaining('Automatic: 200,000 tokens'), findsOneWidget);
    await press(t, l.providerWindowTokens);
    await press(t, l.providerWindowCustom);
    final tokens = find.byKey(const ValueKey('provider-window-tokens'));
    await type(t, tokens, '1023');
    await press(t, 'Apply');
    expect(errorOf(t, tokens), l.providerWindowRange);
    await type(t, tokens, '64000');
    await press(t, l.modelEffort);
    await press(t, 'High');
    await press(t, 'Apply');
    expect(find.text('Thinking level: High · 64,000 tokens'), findsOneWidget);
    await press(t, 'beta');
    await press(t, l.modelEffort);
    await press(t, 'Auto');
    await press(t, 'Apply');
    expect(find.text('beta'), findsNothing);
    expect(server.sent(_patch), isEmpty);
    await press(t, 'Save changes');
    expect(server.sent(_check), isEmpty);
    expect(server.sent(_patch), [
      {
        'model_overrides': {
          'alpha': {'context_window': 64000},
        },
        'model_efforts': {'alpha': 'high'},
      },
    ]);
  });

  final maxInput = find.byKey(const ValueKey('provider-input'));
  final maxOutput = find.byKey(const ValueKey('provider-output'));

  testWidgets('independent input and output ranges and automatic hints', (t) async {
    final server = await openProvider(
      t,
      presetProvider(
        extra: {
          'automatic_inputs': {'alpha': 96000},
        },
      ),
    );
    await t.tap(find.byKey(const ValueKey('provider-add-model')));
    await t.pumpAndSettle();
    t.widget<TRSelect<String>>(modelSelect).onValueChange!('alpha');
    await t.pumpAndSettle();
    expect(t.widget<TRTextField>(maxInput).placeholder, 'Auto: 96,000');
    expect(t.widget<TRTextField>(maxOutput).placeholder, l.providerLimitMissing);
    for (final (input, output) in [('1023', '0'), ('100000001', '100000001'), ('1.5', 'a')]) {
      await type(t, maxInput, input);
      await type(t, maxOutput, output);
      await press(t, 'Apply');
      expect(errorOf(t, maxInput), l.providerWindowRange);
      expect(errorOf(t, maxOutput), l.providerOutputRange);
    }
    await type(t, maxInput, '1024');
    await type(t, maxOutput, '1');
    await press(t, 'Apply');
    expect(find.textContaining('Max input tokens: 1,024'), findsOneWidget);
    expect(find.textContaining('Max output tokens: 1'), findsOneWidget);
    await press(t, 'Save changes');
    expect(server.sent(_patch), [
      {
        'model_input_overrides': {'alpha': 1024},
        'model_output_overrides': {'alpha': 1},
      },
    ]);
  });

  testWidgets('blank removes an output-only override without patching other limits', (t) async {
    final server = await openProvider(
      t,
      presetProvider(
        extra: {
          'model_output_overrides': {'alpha': 256},
          'model_input_overrides': {'beta': 100000000},
          'automatic_outputs': {'alpha': 4096},
        },
      ),
    );
    await press(t, 'alpha');
    expect(t.widget<TRTextField>(maxOutput).controller!.text, '256');
    await type(t, maxOutput, '');
    expect(t.widget<TRTextField>(maxOutput).placeholder, 'Auto: 4,096');
    await press(t, 'Apply');
    expect(find.text('alpha'), findsNothing);
    await press(t, 'Save changes');
    expect(server.sent(_patch), [
      {'model_output_overrides': {}},
    ]);
  });

  testWidgets('a provider without a listing takes typed model settings', (t) async {
    final server = await openProvider(t, presetProvider());
    server.models = <String>[];
    // The default model field already cached a list for this connection.
    await t.tap(find.byKey(const ValueKey('provider-add-model')));
    await t.pumpAndSettle();
    await t.tap(modelSelect);
    await t.pumpAndSettle();
    await press(t, 'Enter a model not in the list');
    await type(t, modelId, 'typed');
    await press(t, l.modelEffort);
    await press(t, 'High');
    await press(t, 'Apply');
    expect(find.text('typed'), findsOneWidget);
  });
}
