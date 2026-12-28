import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/device/feature.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/loading.dart';
import 'package:unum_app/src/pages/instructions_page.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/pages/policy_page.dart';
import 'package:unum_app/src/pages/this_device_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

import 'capture_fonts.dart';

class _Feature extends PlatformFeature {
  @override
  String get id => 'test';
  @override
  String get title => 'Test feature';
  @override
  String get description => 'Test description';
  @override
  IconData get icon => Icons.settings;
  final pending = Completer<bool>();
  int changes = 0;
  @override
  Future<bool> setEnabled(bool enabled) {
    changes++;
    return pending.future;
  }
}

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  final profiles = Completer<AgentProfiles>();
  @override
  Future<AgentProfiles> agents() => profiles.future;
}

Widget _app(Widget page) => MaterialApp(
  theme: TinyrackTheme.light(),
  localizationsDelegates: appDelegates,
  home: AppDensity(child: Scaffold(body: page)),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('device access requires the switch, locks it and restores it on failure', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final feature = _Feature();
    session.device.link.features.add(feature);
    PackageInfo.setMockInitialValues(
      appName: 'Test',
      packageName: 'test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    await session.device.link.init();
    await t.pumpWidget(_app(ThisDeviceSettings(session: session)));
    final label = find.text(feature.description);
    final row = find.ancestor(of: label, matching: find.byType(TRNavigationRow));
    final toggle = find.descendant(of: row, matching: find.byType(TRSwitch));
    await t.ensureVisible(label);
    await t.tap(label);
    await t.pump();
    expect(feature.changes, 0);
    await t.tap(toggle);
    await t.pump();
    expect(feature.changes, 1);
    expect(t.widget<TRSwitch>(toggle).disabled, isTrue);
    feature.pending.completeError(FeatureException('Not allowed'));
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(toggle).disabled, isFalse);
    expect(t.widget<TRSwitch>(toggle).checked, isFalse);
    expect(find.textContaining('Not allowed'), findsOneWidget);
  });
  for (final tag in ['en', 'ko', 'ja']) {
    Widget localized(Widget page, {double scale = 1}) => MaterialApp(
      theme: TinyrackTheme.light(),
      locale: Locale(tag),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: appDelegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: AppDensity(child: Scaffold(body: page)),
    );
    for (final width in [320.0, 390.0, 1280.0]) {
      testWidgets('agent role does not move the page when it loads ($tag, $width)', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = Size(width, 1800);
        addTearDown(t.view.reset);
        final session = _Session();
        addTearDown(session.dispose);
        await t.pumpWidget(localized(InstructionsPage(session: session, id: 'a')));
        final l = t.element(find.byType(InstructionsPage)).l10n;
        final loading = t.getTopLeft(find.text(l.profileDelegate));
        session.api.profiles.complete(
          const AgentProfiles(
            revision: 1,
            defaultId: 'a',
            agents: [AgentProfile(id: 'a', name: 'Test')],
          ),
        );
        await t.pumpAndSettle();
        expect(t.getTopLeft(find.text(l.profileDelegate)), loading);
      });
    }
    testWidgets('permission labels stay readable in narrow rows and large text ($tag)', (t) async {
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      for (final width in [320.0, 390.0]) {
        for (final scale in [1.0, 1.5, 2.0]) {
          t.view.physicalSize = Size(width, 1800);
          final session = DemoSession('settings.policy', '/settings/policy', AppStage.ready);
          addTearDown(session.dispose);
          await t.pumpWidget(
            localized(
              PolicySettings(key: UniqueKey(), session: session),
              scale: scale,
            ),
          );
          await t.pumpAndSettle();
          expect(t.takeException(), isNull);
          final l = t.element(find.byType(PolicySettings)).l10n;
          for (final label in [l.permTools, l.permSkills, l.capsulePermissionTitle]) {
            expect(
              t.getSize(find.text(label)).height,
              lessThanOrEqualTo(24 * scale * 2),
              reason: '$label $width x$scale',
            );
          }
        }
      }
    });
  }
  for (final width in [390.0, 1280.0]) {
    testWidgets('profile model, default and permissions keep their loading slots at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 1800);
      addTearDown(t.view.reset);
      final session = _Session();
      addTearDown(session.dispose);
      await t.pumpWidget(_app(InstructionsPage(session: session, id: 'a')));
      final l = t.element(find.byType(InstructionsPage)).l10n;
      List<Rect> slots() => [
        for (final text in [
          l.commonName,
          l.profileRole,
          l.profileDelegate,
          l.instructionsSource,
          l.instructionsEnable,
          l.skillsInstructions,
          l.instructionsAgentEditOwn,
          l.profileSystem,
          l.profileDefault,
          l.permTools,
          l.permSkills,
          l.capsulePermissionTitle,
        ])
          t.getRect(find.text(text)),
      ];
      final loading = slots();
      session.api.profiles.complete(
        const AgentProfiles(
          revision: 1,
          defaultId: 'a',
          globalInstructions: GlobalInstructions(),
          agents: [AgentProfile(id: 'a', name: 'Test', inheritInstructions: false)],
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(LoadingRegion), findsNothing);
      expect(slots(), loading);
      final delegate = find.text(l.profileDelegate);
      expect(
        t.getSemantics(delegate),
        isSemantics(hasToggledState: true, isToggled: false, hasTapAction: true),
      );
      await t.tap(delegate);
      await t.pumpAndSettle();
      expect(t.getSemantics(delegate), isSemantics(isToggled: true));
      expect(find.text(l.profileNeedsDescription), findsOneWidget);
      await t.enterText(find.byType(EditableText).at(1), 'Review drafts');
      await t.pumpAndSettle();
      expect(find.text(l.profileNeedsDescription), findsNothing);
      expect(t.getSemantics(find.text(l.profileDefault)), isSemantics(isToggled: true, hasTapAction: false));
    });
    testWidgets('MCP pending switch keeps its slot and no-match action clears the query at $width', (
      t,
    ) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 1400);
      addTearDown(t.view.reset);
      final session = DemoSession('settings.mcp', '/settings/mcp', AppStage.ready);
      addTearDown(session.dispose);
      await t.pumpWidget(_app(McpSettings(session: session)));
      await t.pumpAndSettle();
      final l = t.element(find.byType(McpSettings)).l10n;
      final row = find.byKey(ValueKey(session.backend.fixtures.servers.first['id'] as String));
      final toggle = find.descendant(of: row, matching: find.byType(TRSwitch));
      final slot = t.getRect(toggle);
      session.backend.gate.arm(NextResult.hold);
      await t.tap(toggle);
      await t.pump();
      expect(session.backend.gate.waiting, isTrue);
      expect(t.widget<TRSwitch>(toggle).disabled, isTrue);
      expect(t.getRect(toggle), slot);
      session.backend.gate.resume();
      await t.pumpAndSettle();
      expect(t.widget<TRSwitch>(toggle).disabled, isFalse);
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSearch));
      await t.pumpAndSettle();
      await t.enterText(find.byType(EditableText), 'no-match-0123');
      await t.pumpAndSettle();
      expect(row, findsNothing);
      expect(
        t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, l.mcpNoMatches)).disclosure,
        isFalse,
      );
      await t.tap(find.text(l.mcpNoMatches));
      await t.pumpAndSettle();
      expect(row, findsOneWidget);
      expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    });
  }
}
