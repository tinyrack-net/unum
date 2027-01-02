import 'dart:convert';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/home_shell.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart';

const _config = CoreConfig(baseUrl: 'https://example.invalid', token: 'test');
Map<String, dynamic> _project(int i) => {'id': 'p$i', 'name': 'Folder $i', 'env': 'box', 'path': '/$i'};
ConversationSummary _chat(String id, [String? project]) => ConversationSummary.fromJson({
  'id': id,
  'title': 'Chat $id',
  'project': project,
  'created_at': 1,
  'updated_at': 2,
});

class _Session extends AppSession {
  _Session() : super.demo() {
    config = _config;
    stage = AppStage.ready;
  }
  @override
  late final api = CoreApi(_config, client: MockClient((_) async => http.Response('0', 200)));
  final loads = <String>[];
  @override
  Future<void> expandProject(String id) async => loads.add(id);
}

void main() {
  for (final width in [600.0, 686.0, 700.0, 768.0, 1024.0]) {
    testWidgets('touch sidebar has visible commands and positioned long press at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 1024);
      addTearDown(t.view.reset);
      final session = _Session()
        ..projects = [Project.fromJson(_project(0))]
        ..conversations = [_chat('one')];
      addTearDown(session.dispose);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.iOS),
          builder: (_, child) => AppDensity(child: child!),
          home: HomeShell(session: session, location: '/chat', child: HomeShell.menuButton),
        ),
      );
      await t.pumpAndSettle();
      if (width < 768) {
        expect(find.text('Folder 0'), findsNothing);
        await t.tap(find.byType(TRAppShellTrigger));
        await t.pumpAndSettle();
      }
      expect(
        t.getSize(find.byType(TRAppShellSidebar)).width,
        width < 768 ? TRMeasurements.measureXl : TRMeasurements.sidebarCompactWidth,
      );
      for (final (name, action) in [('Folder 0', 'Delete project'), ('Chat one', 'Delete')]) {
        final title = find.text(name);
        final row = find.ancestor(of: title, matching: find.byType(TRNavigationRow));
        final menu = find.descendant(of: row, matching: find.byType(TRMenu));
        expect(menu.hitTestable(), findsOneWidget);
        expect(t.getSize(menu).height, greaterThanOrEqualTo(TRControlMetrics.heightOf(TRUiSize.xl)));
        await t.tap(menu);
        await t.pumpAndSettle();
        expect(find.text(action), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        final point = t.getCenter(title);
        await t.longPressAt(point);
        await t.pumpAndSettle();
        expect(find.byType(TRDrawer), findsNothing);
        expect(t.getTopLeft(find.text(action)).dx, greaterThanOrEqualTo(point.dx));
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.text(action), findsNothing);
      }
    });
  }

  test('the complete directory follows encoded cursors and merges repeated IDs', () async {
    const cursor = 'a &+/=?';
    final requests = <Uri>[];
    final api = CoreApi(
      _config,
      client: MockClient((r) async {
        requests.add(r.url);
        expect(r.url.queryParameters['limit'], '100');
        return http.Response(
          jsonEncode(
            requests.length == 1
                ? {
                    'items': [_project(1)],
                    'next_cursor': cursor,
                  }
                : {
                    'items': [_project(1), _project(2)],
                  },
          ),
          200,
        );
      }),
    );
    expect((await api.projects()).map((p) => p.id), ['p1', 'p2']);
    expect(requests.length, 2);
    expect(requests.last.queryParameters['cursor'], cursor);
  });

  test('project directory rejects unpaged lists and rejects cycling cursors', () async {
    var legacy = true;
    final api = CoreApi(
      _config,
      client: MockClient(
        (_) async => http.Response(
          jsonEncode(
            legacy
                ? [_project(0)]
                : {
                    'items': [_project(0)],
                    'next_cursor': 'same',
                  },
          ),
          200,
        ),
      ),
    );
    await expectLater(api.projects(), throwsFormatException);
    legacy = false;
    await expectLater(api.projects(), throwsA(isA<ApiException>()));
  });

  for (final scope in ['global', 'project', 'folders']) {
    testWidgets('large $scope sidebar has one stable scroll range and lazy rows', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 720);
      addTearDown(t.view.reset);
      final session = _Session()
        ..projects = [for (var i = 0; i < (scope == 'folders' ? 2000 : 1); i++) Project.fromJson(_project(i))]
        ..conversations = [
          if (scope != 'folders')
            for (var i = 0; i < 2000; i++) _chat('$i', scope == 'project' ? 'p0' : null),
          if (scope == 'folders') _chat('linked', 'p1999'),
        ];
      addTearDown(session.dispose);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: HomeShell(
            session: session,
            location: scope == 'folders' ? '/c/linked' : '/c/1999',
            child: const SizedBox(),
          ),
        ),
      );
      await t.pumpAndSettle();
      final list = find.byKey(const PageStorageKey('sidebar'));
      final scroll = find.descendant(of: list, matching: find.byType(Scrollable));
      expect(scroll, findsOneWidget);
      final position = t.state<ScrollableState>(scroll).position;
      final range = position.maxScrollExtent;
      expect(range, greaterThan(30000));
      final last = find.text(scope == 'folders' ? 'Chat linked' : 'Chat 1999');
      expect(find.text(scope == 'folders' ? 'Folder 1000' : 'Chat 1000'), findsNothing);
      final rows = find.descendant(of: list, matching: find.byType(TRNavigationRow));
      expect(rows.evaluate().length, lessThan(80));
      if (scope == 'global') {
        position.jumpTo(range / 2);
        await t.pumpAndSettle();
        final anchor = find.text('Chat 1000');
        final top = t.getTopLeft(anchor).dy;
        session.addConversation(_chat('incoming'));
        await t.pumpAndSettle();
        expect(t.getTopLeft(anchor).dy, closeTo(top, .01));
        session.conversations = session.conversations!.skip(1).toList();
        session.activity.seed([]);
        await t.pumpAndSettle();
      }
      position.jumpTo(range);
      await t.pumpAndSettle();
      expect(position.maxScrollExtent, closeTo(range, .01));
      expect(last.hitTestable(), findsOneWidget);
      expect(t.widget<TRNavigationRow>(find.ancestor(of: last, matching: rows)).selected, isTrue);
      expect(rows.evaluate().length, lessThan(80));
      if (scope == 'folders') {
        expect(session.loads, ['p1999']);
        await t.tap(find.text('Folder 1999'));
        await t.pumpAndSettle();
        expect(last, findsNothing);
        position.jumpTo(0);
        await t.pumpAndSettle();
        position.jumpTo(position.maxScrollExtent);
        await t.pumpAndSettle();
        expect(last, findsNothing);
        expect(
          t.widget<TRNavigationRow>(find.ancestor(of: find.text('Folder 1999'), matching: rows)).selected,
          isTrue,
        );
        await t.tap(find.text('Folder 1999'));
        await t.pumpAndSettle();
        expect(last, findsOneWidget);
        expect(session.loads, ['p1999', 'p1999']);
      }
      await t.pumpWidget(const SizedBox());
    });
  }
}
