import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/loading.dart';
import 'package:unum_app/src/pages/notes_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

class _Api implements CoreApi {
  final folders = Completer<List<Project>>();
  @override
  Future<List<Project>> projects() => folders.future;
  @override
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async => (
    [
      Note.fromJson({'id': 'n', 'title': 'Title', 'content': 'Body', 'revision': 1}),
    ],
    query.isEmpty,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Future<_Api> _mount(WidgetTester t, double width, {bool viewer = false}) async {
  final s = _Session();
  addTearDown(s.dispose);
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, 1000);
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: AppDensity(
          child: NotesPage(session: s, id: viewer ? null : 'new', viewer: viewer, autofocus: viewer),
        ),
      ),
    ),
  );
  return s.api;
}

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('new note loading geometry at $width', (t) async {
      final api = await _mount(t, width);
      final title = t.getRect(find.byType(LoadingField).first);
      final body = t.getRect(find.byType(LoadingField).last);
      final toggle = t.getRect(
        find.ancestor(
          of: find.byType(TRToggleGroup, skipOffstage: false),
          matching: find.byType(LoadingSlot),
        ),
      );
      api.folders.complete([]);
      await t.pumpAndSettle();
      final loadedTitle = t.getRect(find.byType(TRTextField).first);
      final loadedBody = t.getRect(find.byType(TRTextarea));
      final loadedToggle = t.getRect(find.byType(TRToggleGroup));
      expect([title, toggle, body], [loadedTitle, loadedToggle, loadedBody]);
    });
  }
  testWidgets('changing search removes the pagination gap before debounce', (t) async {
    final api = await _mount(t, 390, viewer: true);
    api.folders.complete([]);
    await t.pumpAndSettle();
    final more = find.text(t.element(find.byType(NotesPage)).l10n.commonLoadMore);
    final grid = find.byType(TRPreviewGrid);
    final first = t.getRect(find.text('Title'));
    final footer = find.ancestor(of: more, matching: find.byType(SliverPadding));
    expect(more, findsOneWidget);
    expect(footer, findsOneWidget);
    expect(grid, findsOneWidget);
    await t.enterText(find.byType(EditableText), 'draft');
    await t.pump();
    expect(more, findsNothing);
    expect(t.getRect(find.text('Title')), first);
    expect(find.byType(SliverPadding), findsOneWidget);
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpAndSettle();
    expect(t.getRect(find.text('Title')), first);
    expect(find.byType(SliverPadding), findsOneWidget);
  });
}
