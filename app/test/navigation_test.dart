import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart';

const skill = {
  'id': 's',
  'name': 'Example skill',
  'enabled': true,
  'source': 'system',
  'description': 'Example',
  'files': [],
  'updated_at': 0,
  'body': 'Read only',
};
const note = {'id': 'n', 'title': 'Example note', 'content': 'Body', 'revision': 1};

class _Session extends AppSession {
  @override
  late final api = CoreApi(
    config!,
    client: MockClient((r) async {
      final Object data = switch (r.url.path) {
        '/api/schedules/unread' => 0,
        '/api/diagnostics/prompt' => {'text': 'New chat preview'},
        '/api/settings/providers' => {'providers': [], 'presets': []},
        '/api/settings/instructions' => {'enabled': true, 'content': ''},
        '/api/settings/skills' => {'access': 'read'},
        '/api/settings/mcp' => {'access': 'use'},
        '/api/settings/policy' => {'rules': {}, 'revision': 0, 'mode': 'auto'},
        '/api/settings/features' => {
          'notes': 'read',
          'subagents': {'enabled': false, 'max_concurrent': 2, 'max_steps': 10, 'max_runs_per_turn': 2},
        },
        '/api/skills' => [skill],
        '/api/skills/s' => skill,
        '/api/notes/search' => {
          'results': [note],
          'has_more': false,
        },
        '/api/notes/n' => note,
        '/api/schedules' => {
          'settings': {'enabled': true, 'access': 'read'},
          'tasks': [
            {
              'id': 't',
              'revision': 1,
              'state': 'active',
              'next_at': 123,
              'unread': 0,
              'definition': {
                'name': 'Example task',
                'trigger': {'frequency': 'daily', 'time': '10:00', 'timezone': 'UTC'},
                'action': {'type': 'agent', 'prompt': 'test'},
              },
            },
          ],
        },
        '/api/apps' => ['demo'],
        '/api/apps/demo' => {
          'name': 'demo',
          'stored_keys': 0,
          'script': {'code': 'test', 'tests': ''},
        },
        _ => [],
      };
      return http.Response(jsonEncode(data), 200);
    }),
  );
}

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('production router: every category and detail at $width', (t) async {
      // Match MediaQuery and layout constraints. setSurfaceSize alone leaves
      // the desktop sidebar active inside a phone-sized render surface.
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = _Session()
        ..stage = AppStage.ready
        ..developer = true
        ..config = const CoreConfig(baseUrl: 'http://127.0.0.1:0', token: 'test')
        ..projects = []
        ..conversations = [];
      final router = buildRouter(session)..go('/settings');
      addTearDown(router.dispose);
      await t.pumpWidget(
        MaterialApp.router(
          builder: (_, child) => AppDensity(child: child!),
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
        ),
      );
      Future<void> check(String path) async {
        await t.pumpAndSettle();
        expect(router.state.uri.path, path);
        expect(t.takeException(), isNull, reason: path);
      }

      Future<void> back(String path, {bool header = false}) async {
        if (header) {
          final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label.startsWith('Back')).last;
          await t.tap(button);
        } else {
          expect(await t.binding.handlePopRoute(), isTrue);
        }
        await check(path);
      }

      await check('/settings');
      for (final c in SettingsCategory.values) {
        final url = Routes.settingsCategory(c);
        for (final header in [false, if (width < 600) true]) {
          router.go(url);
          await check(url);
          expect(t.widget<SettingsCategoryPage>(find.byType(SettingsCategoryPage)).category, c);
          await back('/settings', header: header);
        }
      }
      for (final suffix in [
        'skills/s',
        'skills/new',
        'notes/n',
        'notes/new',
        'apps/demo',
        'scheduled-tasks/new',
        'scheduled-tasks/t',
        'scheduled-tasks/t/edit',
        'scheduled-tasks/t/duplicate',
      ]) {
        final url = '/settings/$suffix';
        for (final header in [false, true]) {
          router.go(url);
          await check(url);
          await back(url.substring(0, url.lastIndexOf('/')), header: header);
        }
      }
      // Exercise the row callbacks too: opening a screen must change the URL.
      for (final (slug, row, id) in [
        ('skills', 'Example skill', 's'),
        ('notes', 'Example note', 'n'),
        ('apps', 'demo', 'demo'),
        ('scheduled-tasks', 'Example task', 't'),
      ]) {
        final list = '/settings/$slug';
        router.go(list);
        await check(list);
        final target = find.text(row);
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        await check('$list/$id');
        await back(list);
      }
      await back('/settings');
      await back('/');
      expect(t.getSize(find.byType(TRAppShellMain).last).width, width < 600 ? width : lessThan(width));
      for (final origin in ['/c/example', '/p/example']) {
        router.go(origin);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        router.go('/settings/skills/s');
        await check('/settings/skills/s');
        await back('/settings/skills');
        await back('/settings');
        expect(await t.binding.handlePopRoute(), isTrue);
        await t.pump();
        expect(router.state.uri.path, origin);
      }
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(milliseconds: 100));
    });
  }
}
