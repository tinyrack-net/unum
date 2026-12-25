import 'dart:convert';
import 'dart:io';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/setup_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'auth_page_test.dart' show config, status;

void main() {
  test('Allow all has a consistent name in permission and reset copy', () {
    for (final (tag, name) in [('en', 'Allow all'), ('ko', '모두 허용'), ('ja', 'すべて許可')]) {
      final l = lookupAppLocalizations(Locale(tag));
      expect(l.policyAllowAll, name);
      expect(l.policyResetToAllowAll, contains(name));
      expect(l.policyExceptionsDescription, contains(name));
      expect(l.policyExceptionsDescription, contains(l.policyAskFirst));
      expect(l.policyServiceRulesDescription, contains(name));
    }
  });
  test('localize built-in replies without rewriting custom text or identifiers', () {
    final ko = lookupAppLocalizations(const Locale('ko'));
    expect(ko.commandHelpMessage, isNot(contains('/context')));
    expect(ko.commandHelpMessage, contains('/compact'));
    final en = lookupAppLocalizations(const Locale('en'));
    expect(ko.serverError(en.commandHelpMessage), ko.commandHelpMessage);
    expect(ko.commandHelpMessage, contains('/goal'));
    expect(ko.goalAchieved, '목표 달성');
    expect(ko.serverError('Goal changed during confirmation'), ko.goalChanged);
    expect(
      ko.serverError('Replacing an unfinished goal requires user confirmation'),
      ko.goalConfirmationRequired,
    );
    expect(ko.serverError('Paused by user'), ko.goalPausedByUser);
    expect(ko.serverError('Sign-in denied or expired'), ko.authDenied);
    expect(ko.serverError('service: custom error'), 'service: custom error');
  });
  test('settings, approvals and schedules use the same product terms', () {
    for (final (tag, capsule, vault) in [
      ('en', 'Capsule', 'Vault'),
      ('ko', '캡슐', '볼트'),
      ('ja', 'カプセル', 'ボールト'),
    ]) {
      final l = lookupAppLocalizations(Locale(tag));
      expect(l.settingsUnum, 'Unum');
      expect(l.settingsVault, vault);
      expect(l.requestSaveToVault, contains(vault));
      expect(l.commonCapsule, capsule);
      expect(l.settingsCapsules, startsWith(capsule));
      for (final label in [
        l.activityEditCapsule,
        l.capsuleTool,
        l.activityRunCapsule,
        l.schedulesCapsule('demo'),
      ]) {
        expect(label.toLowerCase(), contains(capsule.toLowerCase()));
      }
    }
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
    expect(find.text('サーバーを設定'), findsOneWidget);
    await t.enterText(find.byType(EditableText), 'example');
    await controller.select('ko');
    await t.pumpAndSettle();
    expect(find.text('서버 설정 시작'), findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, 'example');
    expect(LocaleController(prefs).value, const Locale('ko'));
    await controller.select('system');
    await t.pumpAndSettle();
    expect(LocaleController(prefs).value, isNull);
    expect(find.text('サーバーを設定'), findsOneWidget);
    t.platformDispatcher.localesTestValue = const [Locale('fr')];
    await t.pumpAndSettle();
    expect(find.text('Set up your server'), findsOneWidget);
  });
}
