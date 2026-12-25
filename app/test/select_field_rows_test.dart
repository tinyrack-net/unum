import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/llm_fields.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/session.dart';

class _Session extends Fake implements AppSession {}

class _Api extends Fake implements CoreApi {}

void main() {
  testWidgets('provider connection selects own the full form row including the leading inset', (t) async {
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(body: Text('home')),
      ),
    );
    final context = t.element(find.text('home'));
    final l = context.l10n;
    showTREditor<LlmProviders>(
      context: context,
      builder: (_) => ProviderDialog(session: _Session(), presets: const []),
    );
    await t.pumpAndSettle();
    final form = t
        .widgetList<TRSettingsForm>(find.byType(TRSettingsForm))
        .singleWhere(
          (f) => f.children.whereType<TRSelect<String>>().any((s) => s.label == l.providerProtocol),
        );
    final rows = form.children.whereType<TRSelect<String>>();
    expect(rows.map((s) => s.label), [l.modelProvider, l.providerProtocol]);
    expect(rows.every((s) => s.inlineValue), isTrue);
    final auth = t
        .widgetList<TRSettingsForm>(find.byType(TRSettingsForm))
        .singleWhere((f) => f.children.whereType<TRSelect<String>>().any((s) => s.label == l.providerAuth));
    expect(auth.children.whereType<TRSelect<String>>().single.inlineValue, isTrue);
    expect(auth.children.whereType<TRTextField>().single.obscureText, isTrue);
    final load = find.widgetWithText(TRNavigationRow, l.modelLoad);
    expect(load, findsOneWidget);
    expect(t.widget<TRNavigationRow>(load).disclosure, isFalse);
    expect(t.getRect(load).width, t.getRect(find.byWidget(form)).width);
    expect(find.widgetWithText(TRButton, l.modelLoad), findsNothing);
    final protocol = find.byWidget(rows.last);
    await t.ensureVisible(protocol);
    await t.pumpAndSettle();
    final rect = t.getRect(find.byWidget(form));
    await t.tapAt(Offset(rect.left + 4, t.getCenter(protocol).dy));
    await t.pumpAndSettle();
    expect(find.text('Anthropic Messages', findRichText: true), findsWidgets);
  });

  testWidgets(
    'setup keeps model selection separate from actions and exposes advanced choices as divided rows',
    (t) async {
      final c = LlmFieldsController(baseUrl: '', model: '', serverHasKey: false);
      addTearDown(c.dispose);
      c.select(
        LlmPreset.fromJson({
          'id': 'custom',
          'name': 'Example',
          'base_url': 'https://example.test',
          'protocol': 'chat',
          'auth': 'bearer',
        }),
        LlmDefaults.fromJson({'base_url': '', 'model': '', 'has_key': false, 'presets': []}),
      );
      c.models = ['first', 'second'];
      c.manual = false;
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: LlmFields(controller: c, api: _Api(), setupCode: '', onChanged: () {}),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = t.element(find.byType(LlmFields)).l10n;
      final forms = t.widgetList<TRSettingsForm>(find.byType(TRSettingsForm)).toList();
      final selects = forms.expand((f) => f.children).whereType<TRSelect<String>>();
      expect(selects.map((s) => s.label), [l.providerProtocol, l.providerAuth, l.modelAvailable]);
      expect(selects.map((s) => s.inlineValue), [true, true, false]);
      final commands = forms[2].children.whereType<TRNavigationRow>();
      expect(commands, hasLength(2));
      expect(commands.every((r) => !r.disclosure), isTrue);
      expect(forms.last.children.whereType<TRDisclosureRow>(), hasLength(3));
      expect(find.byType(TRCollapsible), findsNothing);
      Future<void> press(String label) async {
        final target = find.text(label, findRichText: true).last;
        await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
        await t.pumpAndSettle();
        await t.tap(target);
        await t.pumpAndSettle();
      }

      final cards = find.byType(TRDisclosureRow);
      expect(cards, findsNWidgets(3));
      void checkGaps() {
        for (var i = 1; i < 3; i++) {
          final current = t.getRect(cards.at(i)), previous = t.getRect(cards.at(i - 1));
          expect(current.top - previous.bottom, TRLayoutGap.heading);
          expect(current.left, previous.left);
          expect(current.right, previous.right);
        }
      }

      checkGaps();
      final secretCard = find.widgetWithText(TRDisclosureRow, l.providerSecret);
      Finder summary(String value) => find.descendant(of: secretCard, matching: find.text(value));
      expect(summary(l.providerNone), findsOneWidget);
      await press(l.providerSecret);
      final add = find.ancestor(of: find.text(l.providerAddHeader), matching: find.byType(TRNavigationRow));
      expect(t.getSize(add).height, 48);
      expect(t.widget<TRNavigationRow>(add).disclosure, isFalse);
      await press(l.providerAddHeader);
      checkGaps();
      expect(summary(l.providerItemCount(1)), findsOneWidget);
      final value = c.headers.single.value;
      final secret = find.byWidgetPredicate((w) => w is TRTextField && w.controller == value);
      expect(t.widget<TRTextField>(secret).obscureText, isTrue);
      await t.enterText(secret, 'draft');
      await press(l.providerSecret);
      expect(value.text, 'draft');
      await t.enterText(
        find.byWidgetPredicate((w) => w is TRTextField && w.controller == c.baseUrl),
        'https://other.example.test',
      );
      await t.pumpAndSettle();
      expect(value.text, isEmpty);
      expect(c.models, isEmpty);
    },
  );
}
