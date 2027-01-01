import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/density_preferences.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/notifications/settings_section.dart';
import 'package:unum_app/src/pages/chat_settings_page.dart';
import 'package:unum_app/src/pages/general_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show Section;

import 'connect_mobile_push_test.dart' show BrokerFixture, channel;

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

  testWidgets('General changes density immediately and remembers it on this device', (t) async {
    SharedPreferences.setMockInitialValues({'appearance.density': 'unknown'});
    final prefs = await SharedPreferences.getInstance();
    final density = DensityPreferences(prefs);
    addTearDown(density.dispose);
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      DensityPreferencesScope(
        notifier: density,
        child: _app(GeneralSettings(session: session)),
      ),
    );
    await t.pumpAndSettle();
    final context = t.element(find.byType(GeneralSettings));
    final l = context.l10n;
    expect(find.text(l.settingsDensity), findsOneWidget);
    expect(DensityPreferencesScope.modeOf(context), DensityMode.auto);
    var current = l.settingsDensityAuto;
    for (final (mode, label) in [
      (DensityMode.standard, l.settingsDensityStandard),
      (DensityMode.comfortable, l.settingsDensityComfortable),
      (DensityMode.auto, l.settingsDensityAuto),
    ]) {
      await t.tap(find.text(current));
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
      expect(DensityPreferencesScope.modeOf(context), mode);
      await prefs.reload();
      final restored = DensityPreferences(prefs);
      expect(restored.value, mode);
      restored.dispose();
      current = label;
    }
    expect(prefs.containsKey('appearance.density'), isFalse);
  });

  testWidgets('mobile alerts follow availability; retry only checks status', (t) async {
    SharedPreferences.setMockInitialValues({'alerts.enabled': true});
    final session = _Session();
    final fixture = BrokerFixture(preferences: session.activity.preferences)..available = false;
    final push = fixture.push;
    session.linkNotifications.value = push;
    addTearDown(() {
      fixture.messenger.setMockMethodCallHandler(channel, null);
      session.dispose();
    });
    await t.pumpWidget(_app(GeneralSettings(session: session)));
    await t.pumpAndSettle();
    final l = t.element(find.byType(GeneralSettings)).l10n;
    expect(find.text(l.alertSettings), findsNothing);
    await t.runAsync(push.start);
    await t.pumpAndSettle();
    expect(find.text(l.alertSettings), findsNothing);
    fixture.available = true;
    fixture.pending = true;
    await t.runAsync(push.refresh);
    await t.pumpAndSettle();
    expect(find.text(l.connectPushPending), findsOneWidget);
    expect(find.text(l.alertEnabled), findsOneWidget);
    expect(find.text(l.alertWaiting), findsNothing);
    await t.tap(find.text(l.alertEnabled));
    await t.pumpAndSettle();
    fixture.pending = false;
    await t.tap(find.text(l.commonTryAgain));
    for (var i = 0; i < 5 && push.registration.name == 'pending'; i++) {
      await t.pump();
      await t.runAsync(() async => Future<void>.delayed(Duration.zero));
    }
    await t.pumpAndSettle();
    expect(find.text(l.connectPushPending), findsNothing);
    expect(find.text(l.alertShowTitle), findsNothing);
    expect(fixture.actions, ['brokerAvailable', 'GET', 'brokerAvailable', 'GET', 'brokerAvailable', 'GET']);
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
