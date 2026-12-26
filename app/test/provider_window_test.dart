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
