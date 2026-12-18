import 'dart:convert';
import 'dart:io';

import 'package:agent_app/src/chat/request_card.dart';
import 'package:agent_app/src/l10n/localization.dart';
import 'package:agent_app/src/pages/setup_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'auth_page_test.dart' show config, status;

void main() {
  test('localize built-in replies without rewriting custom text or identifiers', () {
    final ko = lookupAppLocalizations(const Locale('ko'));
    const budget =
        'model-x · estimated 31 / 1024 tokens\nSystem & tools: 20 · History: 11 (summary: 3)\nAuto compact at 800 history tokens';
    expect(ko.commandResult(budget), ko.commandBudget('model-x', '31', '1024', '20', '11', '3', '800'));
    expect(ko.commandResult('custom: $budget'), startsWith('custom: model-x'));
    expect(
      ko.browserPrompt('Verify Alex at example.org for this app only'),
      ko.verifyMiniApp('Alex', 'example.org'),
    );
    expect(ko.browserPrompt('Verify Alex at example.org'), 'Verify Alex at example.org');
    expect(ko.serverError('Sign-in denied or expired'), ko.authDenied);
    expect(ko.serverError('service: custom error'), 'service: custom error');
  });
  test('every selectable locale has a name and a complete catalog', () {
    Map<String, dynamic> catalog(String tag) {
      final file = File('lib/src/l10n/arb/app_$tag.arb');
      final data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(data['@@locale'], tag);
      return data;
    }

    final en = catalog('en');
    final tags = AppLocalizations.supportedLocales.map((l) => l.toLanguageTag());
    expect(tags.first, 'en');
    expect(tags, unorderedEquals(LanguagePicker.names.keys));
    for (final tag in tags) {
      final messages = catalog(tag);
      final keys = en.keys.where((k) => !k.startsWith('@'));
      expect(messages.keys.where((k) => !k.startsWith('@')), unorderedEquals(keys), reason: tag);
      for (final key in keys) {
        expect((messages[key] as String).trim(), isNotEmpty, reason: '$tag.$key');
        for (final variable in (en['@$key']?['placeholders'] as Map? ?? {}).keys) {
          expect(messages[key], contains('{$variable'), reason: '$tag.$key');
        }
      }
    }
  });

  testWidgets('language switches preserve setup input and follow system again after reset', (t) async {
    SharedPreferences.setMockInitialValues({'appearance.locale': 'unknown'});
    final prefs = await SharedPreferences.getInstance();
    final controller = LocaleController(prefs);
    expect(controller.value, isNull);
    t.platformDispatcher.localesTestValue = const [Locale('fr'), Locale('ja', 'JP')];
    addTearDown(t.platformDispatcher.clearLocalesTestValue);
    await t.pumpWidget(
      LocaleScope(
        notifier: controller,
        child: ValueListenableBuilder(
          valueListenable: controller,
          builder: (_, locale, _) => MaterialApp(
            locale: locale,
            theme: TinyrackTheme.light(),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: appDelegates,
            home: SetupPage(config: config, status: status(false), onDone: (_) => fail('unexpected setup')),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('AGENT へようこそ'), findsOneWidget);
    await t.enterText(find.byType(EditableText), 'example');
    await controller.select('ko');
    await t.pumpAndSettle();
    expect(find.text('AGENT에 오신 것을 환영합니다'), findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, 'example');
    expect(LocaleController(prefs).value, const Locale('ko'));
    await controller.select('system');
    await t.pumpAndSettle();
    expect(LocaleController(prefs).value, isNull);
    expect(find.text('AGENT へようこそ'), findsOneWidget);
    t.platformDispatcher.localesTestValue = const [Locale('fr')];
    await t.pumpAndSettle();
    expect(find.text('Welcome to AGENT'), findsOneWidget);
  });
}
