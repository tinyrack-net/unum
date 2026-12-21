import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Version implements PodVersion {
  _Version(this.revision);
  @override
  final int revision;
  @override
  String get title => 'Counter';
  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected ${invocation.memberName}');
}

class _Source extends _Version implements PodSource {
  _Source(super.revision);
  @override
  String get id => 'counter';
  @override
  String? get code => revision == 1 ? 'old source' : null;
  @override
  Map<String, String> get files =>
      revision == 1 ? {} : {'server.js': 'server source', 'public/index.html': '<script>example()</script>'};
  @override
  String exportJson() => throw UnsupportedError('Export was cancelled');
}

class _Api implements CoreApi {
  var item = PodSummary.fromJson({
    'has_view': true,
    'id': 'counter',
    'title': 'Counter',
    'revision': 2,
    'generation': 7,
  });
  final writes = <(String, String?, int?)>[];
  final imports = <String>[];
  int reads = 0;
  bool conflict = false;
  @override
  Future<List<PodSummary>> capsuleLibrary() async {
    reads++;
    return [
      item,
      const PodSummary('automation', 'Automation', 1, tools: ['run']),
    ];
  }

  @override
  Future<PodSummary?> managePod(PodSummary pod, String op, {String? title, int? sourceRevision}) async {
    expect(pod, same(item));
    writes.add((op, title, sourceRevision));
    if (conflict) throw const ApiException(409, 'Conflict');
    return op == 'delete' ? null : item;
  }

  @override
  Future<List<PodVersion>> podHistory(String id) async => [_Version(2), _Version(1)];
  @override
  Future<PodSource> podSource(String id, int revision) async => _Source(revision);
  @override
  Future<PodSummary> importPod(String sourceJson) async {
    imports.add(sourceJson);
    return item;
  }

  // Unexpected calls, including runPod and podBundle, fail the test.
  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected ${invocation.memberName}');
}

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final _Api api = _Api();
  @override
  bool get isDemo => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected ${invocation.memberName}');
}

// Avoid asynchronous browser Blob reads in Flutter's fake clock. The live
// Playwright suite exercises the actual downloaded file and file chooser.
class _FixtureFile implements XFile {
  _FixtureFile(String source) : bytes = utf8.encode(source);
  Uint8List bytes;
  int reads = 0;
  int? reportedLength;
  @override
  Future<int> length() async => reportedLength ?? bytes.length;
  @override
  Future<Uint8List> readAsBytes() async {
    reads++;
    return bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected file operation: $invocation');
}

Future<_Api> _show(WidgetTester t, {String? file, XFile? picked}) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: CapsulesSettings(
          session: session,
          pickSource: () async => picked ?? (file == null ? null : _FixtureFile(file)),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return session.api;
}

Future<void> _tap(WidgetTester t, String text) async {
  await t.tap(find.text(text).last);
  await t.pumpAndSettle();
}

Future<void> _menu(WidgetTester t, String text) async {
  await t.tap(find.byType(TRMenu).first);
  await t.pumpAndSettle();
  await _tap(t, text);
}

Future<void> _pick(WidgetTester t) async {
  t.widget<SettingsPage>(find.byType(SettingsPage)).pattern.actions.single.onPressed!();
  await t.pumpAndSettle();
}

void main() {
  testWidgets('each capsule has one row and only views offer the management menu', (t) async {
    final api = await _show(t);
    expect(api.reads, 1);
    expect(find.text('Counter'), findsOneWidget);
    expect(find.text('Automation'), findsOneWidget);
    expect(find.byType(TRMenu), findsOneWidget);
  });
  test('export never transfers user state, identity, approval or revision', () {
    for (final body in [
      {'code': 'example'},
      {
        'files': {'server.js': 'example'},
      },
    ]) {
      final source = PodSource.fromJson({
        'id': 'private',
        'title': 'Example',
        'revision': 4,
        'storage': 'private',
        'browser': true,
        ...body,
      });
      expect(jsonDecode(source.exportJson()), {'format': 'unum-capsule-v1', 'title': 'Example', ...body});
    }
  });
  testWidgets('import rejects extra fields locally', (t) async {
    final api = await _show(
      t,
      file: '{"format":"unum-pod-v1","title":"Example","code":"example","browser":true}',
    );
    await _pick(t);
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(find.textContaining('valid UTF-8'), findsOneWidget);
    expect(api.imports, isEmpty);
  });
  testWidgets('rejects oversized files before reading and changed lengths before consent', (t) async {
    final file = _FixtureFile('{"format":"unum-capsule-v1","title":"Example","code":"ok"}')
      ..reportedLength = 2 * 1024 * 1024 + 1;
    final api = await _show(t, picked: file);
    await _pick(t);
    expect(file.reads, 0);
    expect(find.byType(TRAlertDialog), findsNothing);
    file.reportedLength = file.bytes.length - 1;
    await _pick(t);
    expect(file.reads, 1);
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(api.imports, isEmpty);
  });
  testWidgets('invalid tool manifests never reach consent or upload', (t) async {
    final api = await _show(
      t,
      file: jsonEncode({
        'format': 'unum-capsule-v1',
        'title': 'Example',
        'files': {'server.js': 'export default {}', 'capsule.json': '{"tools":[]}'},
      }),
    );
    await _pick(t);
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(find.textContaining('valid UTF-8'), findsOneWidget);
    expect(api.imports, isEmpty);
  });
  testWidgets('import sends only the reviewed snapshot even if the file changes', (t) async {
    final source = jsonEncode({
      'format': 'unum-capsule-v1',
      'title': 'Ledger',
      'files': {
        'server.js': 'export default {}',
        'capsule.json': jsonEncode({
          'tools': {'sum': {}, 'list': {}},
        }),
      },
    });
    final file = _FixtureFile(source);
    final api = await _show(t, picked: file);
    await _pick(t);
    expect(file.reads, 1);
    expect(find.text('Import “Ledger”?'), findsOneWidget);
    expect(find.textContaining('Tools provided: 2'), findsOneWidget);
    expect(find.textContaining('Data may be transmitted even with Internet off'), findsOneWidget);
    expect(api.imports, isEmpty);
    file.bytes = utf8.encode(source.replaceFirst('Ledger', 'Edited'));
    await _tap(t, 'Import capsule (.json)');
    expect(file.reads, 1);
    expect(api.imports, [source]);
  });
  testWidgets('generation is refreshed before review, a conflict is not replayed', (t) async {
    final api = await _show(t);
    api.item = const PodSummary('counter', 'Counter', 2, hasView: true, generation: 8);
    await _menu(t, 'Delete');
    expect(api.reads, 2);
    api.conflict = true;
    await _tap(t, 'Delete');
    expect(api.writes, [('delete', null, null)]);
    expect(api.reads, 3);
    expect(find.textContaining('This capsule changed'), findsOneWidget);
  });
  testWidgets('changed revision updates the list and requires a new action', (t) async {
    final api = await _show(t);
    api.item = const PodSummary('counter', 'Updated', 3, hasView: true, generation: 8);
    await _menu(t, 'Delete');
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(find.text('Updated'), findsOneWidget);
    expect(find.textContaining('This capsule changed'), findsOneWidget);
    expect(api.writes, isEmpty);
    await _menu(t, 'Delete');
    await _tap(t, 'Delete');
    expect(api.writes, [('delete', null, null)]);
  });
  testWidgets('rename and source-only duplicate use the selected summary; deletion requires confirmation', (
    t,
  ) async {
    final api = await _show(t);
    await _menu(t, 'Rename');
    await t.enterText(find.byType(EditableText), '  Renamed  ');
    await t.pumpAndSettle();
    await _tap(t, 'Rename');
    await _menu(t, 'Duplicate source only');
    await t.enterText(find.byType(EditableText), 'Copy');
    await t.pumpAndSettle();
    await _tap(t, 'Duplicate');
    await _menu(t, 'Delete');
    await _tap(t, 'Cancel');
    expect(api.writes, [('rename', 'Renamed', null), ('duplicate', 'Copy', null)]);
    await _menu(t, 'Delete');
    await _tap(t, 'Delete');
    expect(api.writes.last, ('delete', null, null));
    expect(api.reads, 8);
  });
  testWidgets('restore stops if the current revision changed during history review', (t) async {
    final api = await _show(t);
    await _menu(t, 'Source and history');
    t.widget<TRSelect<int>>(find.byType(TRSelect<int>)).onValueChange!(1);
    await t.pumpAndSettle();
    api.item = const PodSummary('counter', 'Updated', 3, hasView: true, generation: 9);
    await _tap(t, 'Restore version');
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(find.textContaining('This capsule changed'), findsOneWidget);
    expect(find.text('Restore version'), findsNothing);
    expect(api.writes, isEmpty);
    await _tap(t, 'Close');
    expect(find.text('Updated'), findsOneWidget);
  });
  testWidgets('source is inert; restore only after reviewing the selected old version and warning', (
    t,
  ) async {
    final api = await _show(t);
    await _menu(t, 'Source and history');
    String code() => t.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code;
    expect(code(), 'server source');
    expect(find.text('Restore version'), findsNothing);
    t.widget<TRSelect<String>>(find.byType(TRSelect<String>)).onValueChange!('public/index.html');
    await t.pumpAndSettle();
    expect(code(), '<script>example()</script>');
    t.widget<TRSelect<int>>(find.byType(TRSelect<int>)).onValueChange!(1);
    await t.pumpAndSettle();
    expect(code(), 'old source');
    await _tap(t, 'Restore version');
    expect(find.textContaining('turns off Internet and personal data access'), findsOneWidget);
    expect(find.textContaining('current database and key-value data'), findsOneWidget);
    await _tap(t, 'Cancel');
    expect(api.writes, isEmpty);
    api.item = const PodSummary('counter', 'Counter', 2, hasView: true, generation: 9);
    await _tap(t, 'Restore version');
    await _tap(t, 'Restore version');
    expect(api.writes, [('restore', null, 1)]);
    expect(api.reads, 5);
    expect(find.byType(TRCodeBlock), findsNothing);
  });
  for (final format in ['unum-capsule-v1', 'unum-pod-v1']) {
    testWidgets('$format export warns before saving; import requires consent and only refreshes the list', (
      t,
    ) async {
      final json = '{"format":"$format","title":"例","code":"source"}';
      final api = await _show(t, file: json);
      await _menu(t, 'Export source (.json)');
      expect(find.textContaining('source itself may contain private information'), findsOneWidget);
      await _tap(t, 'Cancel');
      for (final action in ['Cancel', 'Import capsule (.json)']) {
        final importAction = t.widget<SettingsPage>(find.byType(SettingsPage)).pattern.actions.single;
        expect(importAction.label, 'Import capsule (.json)');
        importAction.onPressed!();
        await t.pumpAndSettle();
        expect(find.text('Import “例”?'), findsOneWidget);
        expect(find.textContaining('Tools provided:'), findsNothing);
        expect(api.imports, isEmpty);
        await _tap(t, action);
        if (action == 'Cancel') expect(api.imports, isEmpty);
      }
      expect(api.imports, [json]);
      expect(api.reads, 3);
    });
  }
}
