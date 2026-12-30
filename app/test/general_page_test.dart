import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/notifications/settings_section.dart';
import 'package:unum_app/src/pages/chat_settings_page.dart';
import 'package:unum_app/src/pages/general_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show Section;

class _Session extends AppSession {
  _Session() : super.demo() {
    activity.resources.reload = null;
  }
  @override
  bool get isDemo => true;
  @override
  final CoreApi api = _Api();
}

class _Api extends Fake implements CoreApi {
  @override
  Future<ChatSettings> chatSettings() async => ChatSettings.fromJson({
    'defaultSendMode': 'steer',
    'steeringMode': 'all',
    'followUpMode': 'one-at-a-time',
  });
}

Widget _app(Widget page) => MaterialApp(
  theme: TinyrackTheme.light(),
  localizationsDelegates: appDelegates,
  home: Scaffold(body: page),
);

void main() {
  testWidgets('General owns language and supported notifications', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final locale = LocaleController.preview(null);
    addTearDown(locale.dispose);
    await t.pumpWidget(
      LocaleScope(
        notifier: locale,
        child: _app(GeneralSettings(session: session)),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(GeneralSettings)).l10n;
    expect(find.text(l.settingsGeneral), findsOneWidget);
    expect(find.text(l.settingsLanguage), findsOneWidget);
    expect(
      find.byType(AlertSettingsSection),
      session.activity.alerts.supported ? findsOneWidget : findsNothing,
    );
    expect(find.text(l.chatPageTurns), findsNothing);
  });

  testWidgets('Chat separates local display toggles from account sending controls', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(_app(ChatSettingsPage(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(ChatSettingsPage)).l10n;
    Finder section(String title, String scope) =>
        find.byWidgetPredicate((w) => w is Section && w.title == title && w.description == scope);
    final display = section(l.settingsChatDisplay, l.scopeDevice);
    final sending = section(l.settingsChatSending, l.scopeAll);
    expect(find.descendant(of: display, matching: find.byType(TRSwitch)), findsNWidgets(2));
    for (final field in ChatSetting.values) {
      expect(find.descendant(of: sending, matching: find.byKey(ValueKey(field))), findsOneWidget);
    }
    await t.tap(find.descendant(of: display, matching: find.byType(TRSwitch)).first);
    await t.pumpAndSettle();
    expect(session.pageTurns.value, isFalse);
    expect(session.groupTools.value, isTrue);
  });
}
