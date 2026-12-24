import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/files_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';

class _Session extends ChangeNotifier implements AppSession {
  _Session(this.api);
  @override
  final _Api api;
  @override
  final activity = ActivityStore();
  @override
  bool get isDemo => false;
  @override
  late final queries = SessionQueries(api);
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  _Api(this.transfers);
  final List<FileTransfer> transfers;
  final reads = <String>[];
  final writes = <String>[];
  int loads = 0;
  String? fail;
  Completer<void>? keepPending;
  @override
  Future<void> deleteFile(String id) async {
    writes.add('delete $id');
    if (id == fail) throw const ApiException(500, 'uncertain');
    transfers.removeWhere((t) => t.file.id == id);
  }

  @override
  Future<void> keepFile(String id, bool kept) async {
    writes.add('keep $id $kept');
    await keepPending?.future;
    if (id == fail) throw const ApiException(500, 'uncertain');
  }

  @override
  CoreConfig get config => const CoreConfig(baseUrl: 'test');
  int pageSize = 60;
  final pages = <(String, String, String?)>[];
  Completer<void>? pending;
  @override
  Future<FileTimeline> fileTimeline() => filePage();
  @override
  Future<FileTimeline> filePage({
    FileQuery search = const FileQuery(),
    String? cursor,
    int? limit,
    bool summary = false,
  }) async {
    loads++;
    pages.add((search.q, search.filters, cursor));
    await pending?.future;
    final rows = transfers
        .where(
          (t) => t.file.name.toLowerCase().contains(search.q) && (search.filters != 'received' || t.received),
        )
        .toList();
    final start = int.parse(cursor ?? '0');
    final size = limit ?? pageSize;
    return FileTimeline(
      0,
      transfers.length,
      transfers.length,
      rows.skip(start).take(size).toList(),
      matches: rows.length,
      nextCursor: start + size < rows.length ? '${start + size}' : null,
    );
  }

  @override
  Future<List<int>> attachmentBytes(String id) async {
    reads.add(id);
    return 'x'.codeUnits;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

FileTransfer transfer(int i, {int daysAgo = 0, String? name, bool received = true}) {
  final now = DateTime.now();
  return FileTransfer.fromJson({
    'file': {'name': name ?? '$i.txt', 'id': '$i', 'mime': 'text/plain', 'size': 1},
    'sent_at': DateTime(now.year, now.month, now.day - daysAgo, 12).millisecondsSinceEpoch ~/ 1000,
    'received': received,
    'conversation': 'c',
    'title': 'Demo chat',
    'kept': false,
  });
}

Future<_Api> _showFiles(WidgetTester t, List<FileTransfer> transfers, {double width = 900}) async {
  await t.binding.setSurfaceSize(Size(width, 940));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final api = _Api(transfers);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: FilesSettings(session: _Session(api), viewer: true)),
    ),
  );
  await t.pumpAndSettle();
  return api;
}

Future<void> viewAction(WidgetTester t, IconData icon) async {
  await t.tap(find.byIcon(LucideIcons.grid3x3));
  await t.pumpAndSettle();
  await t.tap(find.byIcon(icon));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('keep, not cancel, owns the busy indicator during a bulk write', (t) async {
    final api = await _showFiles(t, [transfer(1)]);
    api.keepPending = Completer<void>();
    await t.longPress(find.text('1.txt'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(LucideIcons.pin));
    await t.pump();
    final l = t.element(find.byType(FilesSettings)).l10n;
    expect(
      [
        for (final b in t.widgetList<TRButton>(find.byType(TRButton)))
          if (b.loading && b.child is Text) (b.child as Text).data,
        for (final b in t.widgetList<TRIconButton>(find.byType(TRIconButton)))
          if (b.loading) b.label,
      ],
      [l.filesKeep],
    );
    api.keepPending!.complete();
    await t.pumpAndSettle();
    expect(api.writes, ['keep 1 true']);
  });
  for (final width in [390.0, 1280.0]) {
    testWidgets('filter reset shares the heading rail and only Apply commits at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 940);
      addTearDown(t.view.reset);
      await _showFiles(t, [transfer(0), transfer(1, received: false)], width: width);
      Future<void> open() async {
        await t.tap(find.byIcon(LucideIcons.listFilter));
        await t.pumpAndSettle();
      }

      Future<void> press(String label) async {
        await t.tap(find.text(label).last);
        await t.pumpAndSettle();
      }

      await open();
      final reset = find.widgetWithText(TRButton, 'Reset');
      expect(t.getTopLeft(find.text('Reset')).dx, closeTo(t.getTopLeft(find.text('Direction')).dx, .1));
      expect(t.getRect(reset).left, greaterThan(TRControlMetrics.focusOffset + TRControlMetrics.focusWidth));
      await press('Received');
      await press('Apply');
      expect(find.text('Results: 1'), findsOneWidget);
      await open();
      expect(t.widget<TRToggle>(find.widgetWithText(TRToggle, 'Received')).pressed, isTrue);
      await press('Reset');
      expect(t.widget<TRToggle>(find.widgetWithText(TRToggle, 'Received')).pressed, isFalse);
      // Dismissing an uncommitted reset must restore the applied filter.
      await t.tapAt(const Offset(2, 2));
      await t.pumpAndSettle();
      expect(find.text('Results: 1'), findsOneWidget);
      await open();
      expect(t.widget<TRToggle>(find.widgetWithText(TRToggle, 'Received')).pressed, isTrue);
      await press('Reset');
      await press('Apply');
      expect(find.text('Results: 1'), findsNothing);
    });
  }
  final thumbnails = find.byType(FileThumbnail);
  testWidgets('search pins the field outside the scrolling gallery and keeps filters', (t) async {
    await _showFiles(t, [for (var i = 0; i < 70; i++) transfer(i)], width: 390);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    final field = find.byType(TRTextField);
    final viewport = find.byType(CustomScrollView);
    final rect = t.getRect(field);
    final header = t.getRect(find.byType(TRPaneHeader));
    final back = t.getRect(find.byIcon(LucideIcons.arrowLeft));
    final filter = t.getRect(find.byIcon(LucideIcons.listFilter));
    expect(back.left - header.left, header.right - filter.right);
    expect(rect.left - back.right, filter.left - rect.right);
    expect(t.getRect(viewport).top, greaterThanOrEqualTo(rect.bottom));
    await t.drag(viewport, const Offset(0, -350));
    await t.pumpAndSettle();
    expect(t.getRect(field), rect);
    expect(find.byIcon(LucideIcons.listFilter), findsOneWidget);
    expect(find.byIcon(LucideIcons.grid3x3), findsNothing);
    await t.tap(find.byIcon(LucideIcons.arrowLeft));
    await t.pumpAndSettle();
    expect(find.byIcon(LucideIcons.grid3x3), findsOneWidget);
  });

  testWidgets('floating grid, list and selection share the Back surface', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final session = _Session(_Api([for (var i = 0; i < 100; i++) transfer(i)]));
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: TRUiDensityScope(
            density: TRUiDensity.comfortable,
            child: FilesSettings(
              session: session,
              viewer: true,
              leading: TRIconButton(label: 'Back', icon: const Icon(LucideIcons.arrowLeft), onPressed: () {}),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    Rect? initial;
    for (final action in [null, LucideIcons.list, LucideIcons.squareCheck]) {
      if (action != null) {
        await viewAction(t, action);
        await t.pumpAndSettle();
      }
      await t.drag(find.byType(CustomScrollView), const Offset(0, -180));
      await t.pumpAndSettle();
      final surfaces = find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(BackdropFilter));
      const groups = 3;
      expect(surfaces, findsNWidgets(groups));
      final back = t.getRect(surfaces.first);
      initial ??= back;
      expect(back, initial);
      expect(back.height, TRControlMetrics.heightOf(TRUiSize.xl));
      for (var i = 1; i < groups; i++) {
        final rect = t.getRect(surfaces.at(i));
        expect(rect.top, back.top);
        expect(rect.bottom, back.bottom);
      }
    }
  });

  testWidgets('gallery reflows with pane width and lazily builds across dates', (t) async {
    final api = await _showFiles(t, [
      for (var i = 0; i < 150; i++) transfer(i, daysAgo: i < 60 ? 0 : i - 59),
    ], width: 320);
    Rect rect(int i) => t.getRect(thumbnails.at(i));
    expect(rect(0).width, rect(0).height);
    expect(rect(1).top, rect(0).top);
    expect(rect(2).top, greaterThan(rect(0).bottom));
    expect(find.text('Today'), findsOneWidget);
    await t.binding.setSurfaceSize(const Size(1152, 940));
    await t.pumpAndSettle();
    expect(rect(2).top, rect(0).top);
    expect(thumbnails.evaluate().length, lessThan(60));
    expect(api.reads, isNot(contains('60')));
    expect(api.reads, isNot(contains('149')));
    await t.scrollUntilVisible(
      find.text('60.txt'),
      520,
      scrollable: find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first,
    );
    await t.pumpAndSettle();
    expect(find.text('Yesterday'), findsOneWidget);
    expect(find.text('60.txt'), findsOneWidget);
    expect(api.pages, contains(('', '', '60')));
    expect(find.text('0.txt'), findsNothing);
  });

  testWidgets('bulk delete confirms unique files, reports partial failure and never replays', (t) async {
    final api = await _showFiles(t, [transfer(1), transfer(1), transfer(2), transfer(3)]);
    api.fail = '2';
    await t.longPress(find.text('1.txt').first);
    await t.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    await t.tap(find.text('2.txt'));
    await t.tap(find.text('3.txt'));
    await t.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.trash2));
    await t.pumpAndSettle();
    expect(find.text('Permanently delete 3 files?'), findsOneWidget);
    await t.tap(find.text('Cancel').last);
    await t.pumpAndSettle();
    expect(api.writes, isEmpty);
    await t.tap(find.byIcon(LucideIcons.trash2));
    await t.pumpAndSettle();
    await t.tap(find.text('Delete').last);
    await t.pumpAndSettle();
    expect(api.loads, 2);
    expect(find.textContaining('1 of 3 files: 2.txt'), findsOneWidget);
    expect(find.text('1.txt'), findsNothing);
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(api.loads, 3);
    expect(api.writes, ['delete 1', 'delete 2', 'delete 3']);
  });

  testWidgets('list selection cancels before search and keeps only selected files', (t) async {
    final api = await _showFiles(t, [transfer(1), transfer(2), transfer(3)]);
    await viewAction(t, LucideIcons.list);
    await t.pumpAndSettle();
    await viewAction(t, LucideIcons.squareCheck);
    await t.pumpAndSettle();
    await t.tap(find.text('1.txt'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(LucideIcons.x));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'txt');
    await t.pumpAndSettle();
    expect(find.byType(TRCheckbox), findsNothing);
    await t.longPress(find.text('2.txt'));
    await t.pumpAndSettle();
    await t.tap(find.text('3.txt'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(LucideIcons.pin));
    await t.pumpAndSettle();
    expect(api.writes, ['keep 2 true', 'keep 3 true']);
    expect(api.loads, 3);
  });

  testWidgets('density menu and pinch keep the focal file in the scrolled viewport', (t) async {
    await _showFiles(t, [for (var i = 0; i < 400; i++) transfer(i, daysAgo: i ~/ 60)], width: 390);
    await t.scrollUntilVisible(
      find.text('84.txt'),
      440,
      scrollable: find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first,
    );
    await t.pumpAndSettle();
    final size = t.getSize(thumbnails.first).width;
    final focus = find.text('86.txt');
    expect(focus.hitTestable(), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.grid3x3));
    await t.pumpAndSettle();
    await t.tap(find.text('Small'));
    await t.pumpAndSettle();
    expect(t.getSize(thumbnails.first).width, lessThan(size));
    expect(focus.hitTestable(), findsOneWidget);
    final p = t.getCenter(focus) - const Offset(0, 50);
    final a = await t.startGesture(p - const Offset(24, 0));
    final b = await t.startGesture(p + const Offset(24, 0));
    await a.moveBy(const Offset(-48, 0));
    await b.moveBy(const Offset(48, 0));
    await a.up();
    await b.up();
    await t.pumpAndSettle();
    expect(t.getSize(thumbnails.first).width, size);
    expect(focus.hitTestable(), findsOneWidget);
    expect(thumbnails.evaluate().length, lessThan(50));
  });

  testWidgets('late search cannot replace a newer term and gallery follows the filtered cursor', (t) async {
    final api = await _showFiles(t, [
      transfer(0, name: 'stale.txt'),
      transfer(1, name: 'final.txt'),
      transfer(2, name: 'final-two.txt'),
    ]);
    api.pageSize = 1;
    api.pending = Completer<void>();
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'stale');
    await t.pump();
    await t.enterText(find.byType(EditableText), 'final');
    api.pending!.complete();
    await t.pumpAndSettle();
    expect(find.text('Results: 2'), findsOneWidget);
    expect(find.text('stale.txt'), findsNothing);
    await t.tap(find.text('final.txt'));
    await t.pumpAndSettle();
    expect(api.pages.last, ('final', '', '1'));
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(api.reads.last, '2');
  });

  testWidgets('both views share options and navigate only matching transfers across days', (t) async {
    await _showFiles(t, [
      transfer(0, name: 'match.txt'),
      transfer(1, name: 'match.txt', received: false),
      transfer(2),
      transfer(3, name: 'match.txt', daysAgo: 1),
    ]);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'MATCH');
    await t.pumpAndSettle();
    final initialFilter = t.getRect(find.byIcon(LucideIcons.listFilter));
    await t.tap(find.byIcon(LucideIcons.listFilter));
    await t.pumpAndSettle();
    await t.tap(find.text('Received'));
    await t.tap(find.text('Apply'));
    await t.pumpAndSettle();
    expect(t.getRect(find.byIcon(LucideIcons.listFilter)), initialFilter);
    expect(find.text('Results: 2'), findsOneWidget);
    expect(thumbnails, findsNWidgets(2));
    for (final list in [false, true]) {
      if (list) {
        expect(find.byIcon(LucideIcons.grid3x3), findsNothing);
        await t.tap(find.byIcon(LucideIcons.arrowLeft));
        await t.pumpAndSettle();
        await viewAction(t, LucideIcons.list);
        await t.tap(find.byIcon(LucideIcons.search));
        await t.pumpAndSettle();
        await t.enterText(find.byType(EditableText), 'MATCH');
        await t.pumpAndSettle();
        expect(thumbnails, findsNothing);
        expect(find.textContaining('Demo chat'), findsNWidgets(2));
      }
      await t.tap(find.byIcon(LucideIcons.ellipsis).first);
      await t.pumpAndSettle();
      for (final option in ['Keep forever', 'Delete', 'Download', 'Demo chat']) {
        expect(find.text(option), findsOneWidget);
      }
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      await t.tap(find.text('match.txt').last);
      await t.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }
  });
}
