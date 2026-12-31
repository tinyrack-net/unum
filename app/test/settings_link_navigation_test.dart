import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/environments_page.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/pages/this_device_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart';

import 'capture_fonts.dart';

const _envs = '/settings/environments';

class _Flow {
  _Flow(this.t, String path) : session = DemoSession('settings.links', path, AppStage.ready);

  final WidgetTester t;
  final DemoSession session;
  late final GoRouter router = buildRouter(session);

  Future<void> start() async {
    addTearDown(session.dispose);
    addTearDown(router.dispose);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(430, 932);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp.router(
        builder: (_, child) => KeyboardBackGuard(child: AppDensity(child: child!)),
        routerConfig: router,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
      ),
    );
    await check(session.initialRoute!);
  }

  Future<void> check(String path) async {
    await t.pumpAndSettle();
    expect(t.takeException(), isNull, reason: path);
    expect(router.state.uri.path, path);
  }

  Future<void> tap(Finder target, String path) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await check(path);
  }

  Future<void> back(String path, {bool header = false}) async {
    if (header) {
      await t.tap(find.byType(SettingsUp));
    } else {
      expect(await t.binding.handlePopRoute(), isTrue);
    }
    await check(path);
  }

  Future<void> visitService(String list) async {
    final server = session.backend.fixtures.servers.first;
    final id = server['id'] as String;
    final row = find.byKey(ValueKey(id));
    expect(find.byType(McpSettings), findsOneWidget);
    await tap(row, '$list/$id');
    expect(t.widget<McpDetail>(find.byType(McpDetail)).id, id);
    await back(list, header: true);
    expect(row, findsOneWidget);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);

  testWidgets('MCP service returns through This device to Environments', (t) async {
    const device = '$_envs/this-device';
    const list = '$device/mcp';
    // The inert demo device has no bundled computer. Enter the gated links by URL.
    final flow = _Flow(t, list);
    await flow.start();
    await flow.visitService(list);
    await flow.back(device);
    expect(find.byType(ThisDeviceSettings), findsOneWidget);
    await flow.back(_envs, header: true);
    expect(find.byType(EnvironmentsPage), findsOneWidget);
    await flow.back('/settings');
  });

  testWidgets('parent environment returns to the WSL distribution before the list', (t) async {
    const guest = '$_envs/env-studio-2';
    final flow = _Flow(t, _envs);
    final envs = flow.session.backend.envs;
    envs.first['os'] = 'windows';
    envs[1]['wsl'] = const WslOrigin('studio-1', 'Ubuntu', 2).toJson();
    await flow.start();
    await flow.tap(find.text('Studio 2'), guest);
    await flow.tap(find.text('Parent environment'), '$guest/parent/env-studio-1');
    String currentId() => t.widget<EnvironmentSettingsPage>(find.byType(EnvironmentSettingsPage)).id;
    expect(currentId(), 'env-studio-1');
    await flow.back(guest, header: true);
    expect(currentId(), 'env-studio-2');
    expect(find.text('Ubuntu'), findsOneWidget);
    await flow.back(_envs);
    expect(find.byType(EnvironmentsPage), findsOneWidget);
  });

  for (final unified in [false, true]) {
    final search = unified ? '/search' : '/settings/search';
    final list = unified ? '$search/settings/mcp' : '$search/mcp';
    testWidgets('$search restores the query after backing out of a service and its category', (t) async {
      final flow = _Flow(t, unified ? Routes.chat : search);
      await flow.start();
      if (unified) {
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyK);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await flow.check(search);
      }
      final input = find.descendant(
        of: unified ? find.byKey(const ValueKey('unified-search')) : find.byType(SettingsSearchPage),
        matching: find.byType(EditableText),
      );
      final query = unified ? ':MCP services' : 'MCP services';
      await t.enterText(input, query);
      await t.pumpAndSettle();
      final result = find.descendant(
        of: find.byType(TRNavigationRow),
        matching: find.text('MCP services', findRichText: true),
      );
      await flow.tap(result, list);
      await flow.visitService(list);
      await flow.back(search);
      expect(t.widget<EditableText>(input).controller.text, query);
      expect(result, findsOneWidget);
      await flow.back(unified ? Routes.chat : '/settings');
    });
  }
}
