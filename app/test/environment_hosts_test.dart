import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/environments_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
  }

  @override
  final _Api api = _Api();
  int unauthorizedCalls = 0;
}

class _Api extends Fake implements CoreApi {
  final hosts = <Completer<List<OnlineDevice>>>[];
  final updates = <String>[];
  int environmentReads = 0;

  @override
  Future<List<EnvInfo>> envs() async {
    environmentReads++;
    return [
      EnvInfo.fromJson({'name': 'studio', 'state': 'connected'}),
    ];
  }

  @override
  Future<List<OnlineDevice>> devices() {
    final read = Completer<List<OnlineDevice>>();
    hosts.add(read);
    return read.future;
  }

  @override
  Future<void> requestDeviceUpdate(String connectionId) async {
    updates.add(connectionId);
  }
}

final _host = OnlineDevice.fromJson({
  'id': 'link',
  'session': 'desktop',
  'name': 'Work PC',
  'update_host': 'studio',
  'update_state': 'idle',
});

Future<_Session> _mount(WidgetTester t) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: EnvironmentsPage(session: session, onUnauthorized: () => session.unauthorizedCalls++),
      ),
    ),
  );
  await t.pumpAndSettle();
  return session;
}

Future<void> _openHost(WidgetTester t) async {
  await t.tap(find.widgetWithText(TRNavigationRow, 'studio'));
  await t.pumpAndSettle();
  expect(find.byType(TRSwitch), findsOneWidget);
}

void main() {
  testWidgets('failed host refresh keeps the update action; retry reads without requeuing', (t) async {
    final api = (await _mount(t)).api;
    api.hosts.single.complete([_host]);
    await t.pumpAndSettle();
    await _openHost(t);
    await t.ensureVisible(find.text('Update'));
    await t.pumpAndSettle();
    await t.tap(find.text('Update'));
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Update')));
    await t.pumpAndSettle();
    expect(api.updates, ['link']);
    api.hosts[1].completeError(const ApiException(503, 'Hosts unavailable'));
    await t.pumpAndSettle();
    expect(find.text('studio'), findsOneWidget);
    expect(t.widget<SettingsErrorState>(find.byType(SettingsErrorState)).message, 'Hosts unavailable');
    await _openHost(t);
    expect(find.text('Update'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(api.environmentReads, 3);
    api.hosts[2].complete([]);
    await t.pumpAndSettle();
    expect(find.byType(SettingsErrorState), findsNothing);
    expect(api.updates, ['link']);
    await _openHost(t);
    expect(find.text('Update'), findsNothing);
  });

  testWidgets('host authentication failure goes to the session handler, not retry', (t) async {
    final session = await _mount(t);
    session.api.hosts.single.completeError(const ApiException(401, 'Expired'));
    await t.pumpAndSettle();
    expect(session.unauthorizedCalls, 1);
    expect(find.byType(SettingsErrorState), findsNothing);
  });

  for (final expired in [false, true]) {
    testWidgets('superseded host ${expired ? '401' : 'success'} cannot replace a newer result', (t) async {
      final session = await _mount(t);
      final old = session.api.hosts.single;
      session.queries.invalidate([Queries.devices]);
      t.widget<SettingsPage>(find.byType(SettingsPage)).retry!();
      await t.pumpAndSettle();
      session.api.hosts[1].complete([_host]);
      await t.pumpAndSettle();
      if (expired) {
        old.completeError(const ApiException(401, 'Expired'));
      } else {
        old.complete([]);
      }
      await t.pumpAndSettle();
      expect(session.unauthorizedCalls, 0);
      expect(find.byType(SettingsErrorState), findsNothing);
      await _openHost(t);
      expect(find.text('Update'), findsOneWidget);
    });
  }
}
