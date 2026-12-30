import 'package:unum_app/src/pages/settings_page.dart' show SettingsCategory;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/archive_page.dart';
import 'package:unum_app/src/pages/data_page.dart';
import 'package:unum_app/src/pages/environments_page.dart';
import 'package:unum_app/src/pages/files_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
  }

  @override
  final _Api api = _Api();
}

class _Api implements CoreApi {
  int reads = 0;
  final summaries = <bool>[];
  final retry = Completer<void>();

  Future<void> read() async {
    if (++reads == 1) throw const ApiException(503, 'Unavailable');
    await retry.future;
  }

  @override
  Future<ArchiveList> archiveList({String query = '', String? cursor}) async {
    if (summaries.isEmpty) await read();
    return ArchiveList.fromJson({'days': 0, 'conversations': []});
  }

  @override
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) {
    summaries.add(summary);
    return fileTimeline();
  }

  @override
  Future<FileTimeline> fileTimeline() async {
    await read();
    return const FileTimeline(0, 0, 0, []);
  }

  @override
  Future<List<OnlineDevice>> devices() async => [];

  @override
  Future<List<EnvInfo>> envs() async {
    await read();
    return [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

void main() {
  final pages = <String, Widget Function(_Session)>{
    'files settings': (s) => DataSettings(session: s, category: SettingsCategory.files),
    'archive settings': (s) => DataSettings(session: s, category: SettingsCategory.archive),
    'archive': (s) => ArchiveSettings(session: s),
    'files': (s) => FilesSettings(session: s),
    'archive viewer': (s) => ArchiveSettings(session: s, viewer: true),
    'files viewer': (s) => FilesSettings(session: s, viewer: true),
    'envs': (s) => EnvironmentsPage(session: s, onUnauthorized: () => fail('unauthorized')),
  };
  for (final page in pages.entries) {
    testWidgets('${page.key}: automatic reconnect recovery and duplicate retry suppression', (t) async {
      final session = _Session();
      addTearDown(session.dispose);
      session.activity.resources.reload = null;
      void snapshot() => session.activity.accept({
        'type': 'snapshot',
        'activities': [],
        'resources': {
          'instance_id': 'server',
          'projects': 0,
          'conversations': 0,
          'collections': {'envs': 0, 'files': 0},
        },
      });
      snapshot();
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(body: page.value(session)),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byIcon(LucideIcons.refreshCw), findsNothing);
      final retry = t.widget<SettingsErrorState>(find.byType(SettingsErrorState)).retry!;
      retry();
      retry();
      await t.pump();
      expect(session.api.reads, 2);
      session.api.retry.complete();
      await t.pumpAndSettle();
      expect(find.byType(SettingsErrorState), findsNothing);
      expect(find.byIcon(LucideIcons.refreshCw), findsNothing);
      expect(session.api.reads, 2);
      if (page.key != 'envs') {
        final viewer = !page.key.endsWith('settings');
        expect(find.byType(EditableText), findsNothing);
        if (viewer) expect(find.byIcon(LucideIcons.search), findsOneWidget);
        expect(find.byType(TRSelect<int>), viewer ? findsNothing : findsOneWidget);
        for (final select in t.widgetList<TRSelect<int>>(find.byType(TRSelect<int>))) {
          expect(select.inlineValue, isTrue);
          expect(select.helperText, isNull);
          expect(select.items.map((i) => i.value), [0, 7, 30, 90, 180, 365]);
        }
        if (page.key.startsWith('files')) {
          expect(find.byIcon(LucideIcons.listFilter), viewer ? findsOneWidget : findsNothing);
          expect(find.textContaining('0 B'), findsNothing);
        }
      }
      session.activity.resources.disconnect();
      snapshot();
      await t.pump(const Duration(milliseconds: 200));
      await t.pumpAndSettle();
      expect(session.api.reads, 3);
      if (page.key == 'files settings') expect(session.api.summaries, [true, true, true]);
      expect(find.byType(SettingsErrorState), findsNothing);
    });
  }
}
