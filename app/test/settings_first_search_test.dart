import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';

void main() {
  for (final (language, word) in [('ko', '외부도구'), ('en', 'connecting tools'), ('ja', 'MCP')]) {
    testWidgets('search by purpose and keep default list short: $language', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 760);
      addTearDown(t.view.reset);
      final session = Scenario.find('settings.search')!.create()..developer = false;
      addTearDown(session.dispose);
      final locale = Locale(language);
      final l = lookupAppLocalizations(locale);
      Future<void> show(String query) async {
        await t.pumpWidget(
          MaterialApp(
            locale: locale,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: SettingsCategoryList(session: session, compact: true, query: query),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      await show('  ');
      expect(find.text(l.settingsMcpDescription), findsNothing);
      expect(find.text(l.instructionsGlobal), findsNothing);
      expect(find.text(l.settingsFiles), findsOneWidget);
      expect(find.text(l.archiveTitle), findsOneWidget);
      await show(l.chatGroupTools);
      expect(find.text(l.chatGroupTools), findsOneWidget);
      expect(find.text('${l.settingsChat} › ${l.settingsChatDisplay}'), findsOneWidget);
      await show(l.manageFiles);
      expect(find.text(l.settingsFiles), findsNothing);
      await show(l.filesRetention);
      expect(find.text(l.settingsFiles), findsOneWidget);
      await show(word);
      expect(find.text(l.settingsMcp), findsOneWidget);
      expect(find.text(l.settingsMcpDescription), findsOneWidget);
      expect(
        t
            .widget<TRNavigationRow>(
              find.ancestor(of: find.text(l.settingsMcp), matching: find.byType(TRNavigationRow)),
            )
            .onPressed,
        isNotNull,
      );
      await show(l.settingsAboutDescription);
      expect(find.text(l.settingsAboutDescription), findsOneWidget);
      await show(l.settingsDeveloperDescription);
      expect(find.text(l.developerOptions), findsNothing);
      await show(l.modelKey);
      expect(find.text(l.settingsModel), findsOneWidget);
    });
  }
}
