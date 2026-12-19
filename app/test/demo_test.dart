import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'core.token': 'live', 'developer.server': 'live'}));
  test('demo auth cannot persist or reconnect to a real address', () async {
    final session = Scenario.find('auth.login')!.create();
    addTearDown(session.dispose);
    expect(session.device.isEmpty, isTrue);
    await session.connect('https://example.org', () => true);
    await session.signedIn(await CoreApi(session.config!).login(password: 'fake', deviceName: 'demo'));
    expect(session.stage, AppStage.ready);
    expect(() => session.config!.ws('/ws'), throwsStateError);
    await expectLater(
      session.api.deleteMcp('missing'),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 501)),
    );
    await session.signOut();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('core.token'), 'live');
    expect(prefs.getString('developer.server'), 'live');
  });
  test('environment changes are scoped to one scenario', () async {
    final scenario = Scenario.find('env.empty')!;
    final session = scenario.create();
    final other = scenario.create();
    addTearDown(session.dispose);
    addTearDown(other.dispose);
    await session.api.createEnv(name: 'local', provider: 'node');
    expect((await session.api.envs()).single.name, 'local');
    expect(await other.api.envs(), isEmpty);
    await session.api.deleteEnv('local');
    expect(await session.api.envs(), isEmpty);
  });
  test('approval remains pending until answered and resets with the scenario', () async {
    final session = Scenario.find('chat.approval')!.create();
    final socket = ChatConnection(session.config!);
    addTearDown(session.dispose);
    addTearDown(socket.close);
    await socket.connect();
    final opened = socket.events.first;
    socket.open('demo');
    expect(((await opened as Opened).items.last as RequestItem).state, isA<RequestPending>());
    final events = socket.events.take(2).toList();
    socket.approve('review');
    expect(await events, [isA<RequestUpdated>(), isA<TurnDone>()]);
  });
  testWidgets('controller switches routes, resets and returns to the original session', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final live = AppSession();
    final locale = LocaleController(prefs);
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(DemoHost(session: live, locale: locale, initial: Scenario.all.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final first = tester.widget<UnumApp>(find.byType(UnumApp)).session;
    await tester.tap(find.bySemanticsLabel('UI demo mode').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('env.empty'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('env.empty'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<DemoPanel>(find.byType(DemoPanel)).scenario.id, 'env.empty');
    expect(tester.widget<UnumApp>(find.byType(UnumApp)).session, isNot(first));
    await tester.tap(find.bySemanticsLabel('UI demo mode').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exit demo'));
    await tester.pump();
    expect(tester.widget<UnumApp>(find.byType(UnumApp)).session, same(live));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('every registered scenario mounts without a live session', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final live = AppSession();
    final locale = LocaleController(prefs);
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    for (final scenario in Scenario.all) {
      await tester.pumpWidget(
        DemoHost(key: ValueKey(scenario.id), session: live, locale: locale, initial: scenario),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull, reason: scenario.id);
      expect(find.byType(DemoPanel), findsOneWidget);
      expect(live.config, isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
