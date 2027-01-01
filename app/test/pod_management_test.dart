import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

import 'capture_fonts.dart';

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

const _tokenId = '68be8e38-4cda-4332-ac28-6e21623b8e0e';
const _accessToken = 381729405182713;
const _access = <String, dynamic>{
  'revision': _accessToken,
  'source_revision': 2,
  'tools': {'notes_read': 'ask'},
  'network': {'https://reports.example.test:8443': 'deny'},
  'credentials': {
    'reports': {
      'title': 'Report service',
      'kind': 'api_token',
      'origins': ['https://reports.example.test:8443'],
      'fields': ['token'],
      'bound_origins': ['https://reports.example.test:8443'],
      'id': _tokenId,
    },
  },
  'environments': {'workspace': null},
  'profiles': {'account': 'work'},
};

class _Api implements CoreApi {
  CapsuleAccess? saved;
  @override
  Future<List<SecretUsage>> secretUsage(String id) async => [];

  @override
  Future<SecretInfo> createSecret({
    required String kind,
    required String name,
    required List<String> origins,
    required Map<String, String> fields,
  }) async {
    expect(kind, 'api_token');
    expect(origins.single, 'https://reports.example.test:8443');
    return SecretInfo.fromJson({
      'id': 'created',
      'name': name,
      'kind': kind,
      'origins': origins,
      'fields': fields.keys.toList(),
      'updated_at': 1,
    });
  }

  bool replacement = false;
  int runs = 0;
  bool allowRun = false;
  @override
  Future<PodView> runPod(
    String id, {
    required int revision,
    int? generation,
    Map<String, String> fields = const {},
  }) async {
    if (!allowRun) fail('Unexpected execution');
    return PodView(revision, ++runs, '<p>Account snapshot $runs</p>');
  }

  Map<String, dynamic> accessResponse = _access;
  int? sourceRevision = 2;
  int saveAttempts = 0;
  @override
  Future<CapsuleAccess> capsuleAccess(String id) async {
    expect(id, item.id);
    return CapsuleAccess.fromJson({...accessResponse, 'source_revision': sourceRevision});
  }

  @override
  Future<CapsuleAccess> saveCapsuleAccess(String id, CapsuleAccess access) async {
    expect(id, item.id);
    saveAttempts++;
    if (conflict) throw const ApiException(409, 'Conflict');
    return saved = access;
  }

  @override
  Future<List<SecretInfo>> secrets() async => [
    for (final (id, kind, origin) in [
      (_tokenId, 'api_token', 'https://reports.example.test:8443'),
      if (replacement) ('second', 'api_token', 'https://reports.example.test:8443'),
      ('wrong-port', 'api_token', 'https://reports.example.test'),
      ('wrong-kind', 'login', 'https://reports.example.test:8443'),
    ])
      SecretInfo.fromJson({
        'id': id,
        'name': id == 'second' ? 'Team account' : 'Reports API',
        'kind': kind,
        'origins': [origin],
        'fields': ['token'],
        'updated_at': 1,
      }),
  ];
  @override
  Future<List<EnvInfo>> envs() async => [
    EnvInfo.fromJson({'name': 'studio', 'state': 'connected'}),
  ];
  @override
  Future<List<BrowserProfile>> browserProfiles() async => [const BrowserProfile('work', 'Work')];

  var item = PodSummary.fromJson({
    'has_view': true,
    'id': 'counter',
    'title': 'Counter',
    'revision': 2,
    'generation': 7,
  });
  final writes = <(String, String?, int?)>[];
  final metadata = <(String, String, String, String, String)>[];
  @override
  Future<PodSummary> updatePodMetadata(
    PodSummary pod, {
    required String title,
    required String description,
    required String icon,
    required String color,
  }) async {
    if (pod.hasView) expect(pod, same(item));
    metadata.add((pod.id, title, description, icon, color));
    return pod;
  }

  final imports = <String>[];
  int reads = 0;
  bool conflict = false;
  @override
  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async {
    reads++;
    return CapsulePage([
      item,
      const PodSummary('automation', 'Daily report', 1, tools: ['run']),
    ]);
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

  // Unexpected calls, including podBundle, fail the test.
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

Future<_Api> _show(
  WidgetTester t, {
  String? file,
  XFile? picked,
  bool running = false,
  bool dark = false,
  GlobalKey? boundary,
  PodSummary? item,
  Locale locale = const Locale('en'),
}) async {
  final session = _Session();
  if (item != null) session.api.item = item;
  session.api.allowRun = running;
  addTearDown(session.dispose);
  await t.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appDelegates,
        theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
        home: Scaffold(
          body: CapsulesSettings(
            session: session,
            name: running ? 'counter' : null,
            launch: running ? CapsuleLaunch('counter', 2) : null,
            pickSource: () async => picked ?? (file == null ? null : _FixtureFile(file)),
          ),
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

final _l = lookupAppLocalizations(const Locale('en'));

Finder _options(String title) =>
    find.byWidgetPredicate((w) => w is TRMenu && w.label == _l.commonOptions(title));

Future<void> _menu(WidgetTester t, String text, {String title = 'Counter'}) async {
  await t.tap(_options(title));
  await t.pumpAndSettle();
  await _tap(t, text);
}

Future<void> _chooseMark(WidgetTester t, String key) async {
  final control = find.byKey(ValueKey('capsule-$key'));
  await t.ensureVisible(control);
  await t.pumpAndSettle();
  await t.tap(control);
  await t.pumpAndSettle();
}

Future<void> _pick(WidgetTester t) async {
  t
      .widget<SettingsPage>(find.byType(SettingsPage))
      .pattern
      .actions
      .singleWhere((action) => action.label == _l.capsuleImport)
      .onPressed!();
  await t.pumpAndSettle();
}

Future<void> _capture(WidgetTester t, GlobalKey key, String name) async {
  final out = Platform.environment['CAPSULE_ACCOUNT_CAPTURES'];
  if (out == null) return;
  final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await t.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$out/$name.png').writeAsBytes(data!.buffer.asUint8List());
  });
}

Finder _saveHeader() => find.byWidgetPredicate((w) => w is TRIconButton && w.label == _l.commonSave);

Future<void> _saveEditor(WidgetTester t) async {
  await t.tap(_saveHeader());
  await t.pumpAndSettle();
}

Future<void> _checkAccountDetails(WidgetTester t, Matcher matcher) async {
  await t.tap(_options('reports'));
  await t.pumpAndSettle();
  expect(find.text(_l.capsuleAccountCreate), findsOneWidget);
  expect(find.text(_l.capsuleAccountDetails), matcher);
  await t.tapAt(const Offset(1, 1));
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final (variant, size, dark) in [
    ('desktop-light', const Size(1120, 820), false),
    ('mobile-dark', const Size(390, 844), true),
  ]) {
    testWidgets('connected accounts stages a replacement without changing other scopes: $variant', (t) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      final key = GlobalKey();
      final api = await _show(t, dark: dark, boundary: key)
        ..replacement = true;
      await _menu(t, _l.capsuleAccounts);
      expect(find.byType(TRSelect<CapsuleDecision>), findsNothing);
      expect(find.byType(TRSelect<String>), findsOneWidget);
      await _checkAccountDetails(t, findsOneWidget);
      final vault = t.widget<TRSelect<String>>(find.byType(TRSelect<String>));
      expect(vault.items.map((i) => i.value), ['', _tokenId, 'second', 'wrong-port']);
      vault.onValueChange!('second');
      await t.pumpAndSettle();
      expect(api.saveAttempts, 0);
      expect(find.text('Team account'), findsOneWidget);
      await _capture(t, key, 'capsule-accounts-$variant');
      await _saveEditor(t);
      expect(api.saveAttempts, 1);
      final expected = CapsuleAccess.fromJson(_access);
      expected.credentials['reports']!.bind('second');
      expect(api.saved!.toJson(), expected.toJson());
    });
  }
  for (final (lang, size, dark) in [
    ('ko', const Size(390, 844), true),
    ('ja', const Size(1120, 920), false),
  ]) {
    testWidgets('permission rules precede resource and account connections: $lang', (t) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      final key = GlobalKey();
      final locale = Locale(lang);
      final l = lookupAppLocalizations(locale);
      final api = await _show(t, boundary: key, dark: dark, locale: locale);
      api.accessResponse = {
        ..._access,
        'tools': {'notes_read': 'ask', 'notes_list': 'inherit'},
      };
      await t.tap(find.byWidgetPredicate((w) => w is TRMenu && w.label == l.commonOptions('Counter')));
      await t.pumpAndSettle();
      await _tap(t, l.capsulePermissions);
      expect(find.text(l.capsuleAccessRuleSummary(1, 1)), findsOneWidget);
      final bindings = find.text(l.capsuleAccessBindings);
      final network = find.byKey(ValueKey('${l.sourceNetwork}:https://reports.example.test:8443'));
      final vault = find.byKey(ValueKey('${l.settingsVault}:reports'));
      expect(t.getTopLeft(network).dy, lessThan(t.getTopLeft(bindings).dy));
      expect(t.getTopLeft(bindings).dy, lessThan(t.getTopLeft(vault).dy));
      await _capture(t, key, 'permissions-$lang');
      if (dark) {
        await t.ensureVisible(find.byType(TRSwitch).last);
        await t.pumpAndSettle();
        await _capture(t, key, 'connections-$lang');
      }
      expect(api.saveAttempts, 0);
    });
  }
  testWidgets('permissions preselect a newly created account and postpone binding until save', (t) async {
    await t.binding.setSurfaceSize(const Size(1120, 920));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final key = GlobalKey();
    final api = await _show(t, boundary: key);
    await _menu(t, _l.capsulePermissions);
    await _menu(t, _l.capsuleAccountCreate, title: 'reports');
    await t.enterText(find.byType(EditableText).last, 'fixture');
    await t.pumpAndSettle();
    await _saveEditor(t);
    expect(api.saveAttempts, 0);
    expect(find.textContaining('created'), findsWidgets);
    await _capture(t, key, 'capsule-permissions-created');
    await _menu(t, _l.capsuleAccountDetails, title: 'reports');
    expect(find.text(_l.commonDelete), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(api.saveAttempts, 0);
    await _saveEditor(t);
    expect(api.saved!.credentials['reports']!.id, 'created');
  });
  testWidgets('saving a disconnect closes the running view without executing again', (t) async {
    final api = await _show(t, running: true);
    expect(find.textContaining('Account snapshot 1'), findsOneWidget);
    await _menu(t, _l.capsuleAccounts);
    await _menu(t, _l.capsuleAccountDisconnect, title: 'reports');
    await _checkAccountDetails(t, findsNothing);
    expect(api.saveAttempts, 0);
    await _saveEditor(t);
    expect(api.saved!.credentials['reports']!.id, isNull);
    expect(find.textContaining('Account snapshot 1'), findsNothing);
    expect(api.runs, 1);
    await _tap(t, _l.capsuleOpen);
    expect(find.textContaining('Account snapshot 2'), findsOneWidget);
  });
  test('capsule access round trips all scopes and explicit nulls', () async {
    final methods = <String>[];
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((req) async {
        methods.add(req.method);
        expect(req.url.path, '/api/capsules/counter/access');
        if (req.method == 'PUT') expect(jsonDecode(req.body), _access);
        return http.Response(jsonEncode(_access), 200);
      }),
    );
    final snapshot = await api.capsuleAccess('counter');
    expect((await api.saveCapsuleAccess('counter', snapshot)).toJson(), _access);
    expect(methods, ['GET', 'PUT']);
  });
  for (final (decision, label, mobile) in [
    (CapsuleDecision.inherit, _l.capsuleAccessInheritGlobal, true),
    (CapsuleDecision.inherit, _l.capsuleAccessInheritGlobal, false),
    (CapsuleDecision.allow, _l.permAllow, false),
    (CapsuleDecision.deny, _l.permDeny, false),
  ]) {
    final suffix = mobile ? '-mobile-dark' : '';
    testWidgets('websearch permissions: ${decision.name} browser_snapshot and bind search profile$suffix', (
      t,
    ) async {
      await t.binding.setSurfaceSize(mobile ? const Size(390, 844) : const Size(1120, 820));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final key = GlobalKey();
      const item = PodSummary('websearch', 'Web search', 2, tools: ['lookup']);
      final api = await _show(t, boundary: key, item: item, dark: mobile);
      // Server projection of lookup.calls and permissions.profiles, not a client-side manifest parser.
      api.accessResponse = const {
        'revision': _accessToken,
        'tools': {'browser_open': 'allow', 'browser_snapshot': 'ask'},
        'network': <String, dynamic>{},
        'credentials': <String, dynamic>{},
        'environments': <String, dynamic>{},
        'profiles': {'search': null},
      };
      await _menu(t, _l.capsulePermissions, title: item.title);
      expect(find.text('browser_open'), findsOneWidget);
      expect(find.text('browser_snapshot'), findsOneWidget);
      expect(find.byType(TRSelect<CapsuleDecision>), findsNWidgets(2));
      for (final name in [
        'ask_user',
        'request_credential',
        'browser_request_help',
        'browser_enter_code',
        'browser_dialog',
      ]) {
        expect(find.textContaining(name), findsNothing);
      }
      await _tap(t, _l.permAsk);
      await _tap(t, label);
      await _tap(t, _l.capsuleAccessUnbound);
      await _tap(t, 'Work');
      expect(api.saveAttempts, 0);
      await _capture(t, key, 'websearch-${decision.name}$suffix');
      await _saveEditor(t);
      expect(api.saveAttempts, 1);
      expect(api.saved!.toJson(), {
        ...api.accessResponse,
        'source_revision': item.revision,
        'tools': {'browser_open': 'allow', 'browser_snapshot': decision.name},
        'profiles': {'search': 'work'},
      });
    });
  }

  testWidgets('permissions list only matching Vault IDs, unbind and save exact scopes', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsulePermissions);
    expect(find.text('Counter · ${_l.capsuleVersion} 2'), findsOneWidget);
    TRSelect<String> picker(String key) => t.widget(find.byKey(ValueKey(key)));
    final vault = picker('Vault:reports');
    expect(vault.items.map((i) => i.value), ['', _tokenId, 'wrong-port']);
    vault.onValueChange!('');
    picker('Environments:workspace').onValueChange!('studio');
    picker('Browser profiles:account').onValueChange!('');
    t
        .widget<TRSelect<CapsuleDecision>>(
          find.byKey(const ValueKey('Network:https://reports.example.test:8443')),
        )
        .onValueChange!(CapsuleDecision.allow);
    await t.pumpAndSettle();
    await _saveEditor(t);
    final saved = api.saved!;
    expect(saved.accessToken, _accessToken);
    expect(saved.sourceRevision, 2);
    expect(saved.credentials['reports']!.id, isNull);
    expect(saved.credentials['reports']!.boundOrigins, isEmpty);
    expect(saved.environments['workspace'], 'studio');
    expect(saved.profiles['account'], isNull);
    expect(saved.network, {'https://reports.example.test:8443': CapsuleDecision.allow});
    expect(saved.tools, {'notes_read': CapsuleDecision.ask});
  });
  testWidgets('a conflicting access save is not replayed', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsulePermissions);
    t.widget<TRSelect<String>>(find.byKey(const ValueKey('Vault:reports'))).onValueChange!('');
    await t.pumpAndSettle();
    api.conflict = true;
    await _saveEditor(t);
    expect(find.text(_l.capsuleChanged), findsWidgets);
    expect(find.byKey(const ValueKey('Vault:reports')), findsOneWidget);
    expect(t.widget<TRIconButton>(_saveHeader()).onPressed, isNull);
    expect(api.saveAttempts, 1);
    expect(api.saved, isNull);
  });
  testWidgets('legacy server cannot authorize an unversioned source', (t) async {
    final api = await _show(t);
    api.sourceRevision = null;
    await _menu(t, _l.capsulePermissions);
    expect(find.text(_l.capsuleAccessUpdateRequired), findsWidgets);
    expect(api.saveAttempts, 0);
  });
  testWidgets('never edit stale scopes', (t) async {
    final api = await _show(t);
    api.sourceRevision = 3;
    await _menu(t, _l.capsulePermissions);
    expect(find.text(_l.capsuleChanged), findsWidgets);
    expect(api.saved, isNull);
  });

  testWidgets('each capsule card has a separate options trigger', (t) async {
    final api = await _show(t);
    expect(api.reads, 1);
    expect(find.text('Counter'), findsOneWidget);
    expect(find.text('Daily report'), findsOneWidget);
    expect(_options('Counter'), findsOneWidget);
    expect(_options('Daily report'), findsOneWidget);
    await t.tap(_options('Counter'));
    await t.pumpAndSettle();
    expect(find.text(_l.capsulePermissions), findsOneWidget);
    expect(find.text(_l.capsuleSourceCode), findsOneWidget);
    expect(api.reads, 1);
  });
  testWidgets('automation allows editing but keeps view-only commands out of its menu', (t) async {
    final api = await _show(t);
    await t.tap(_options('Daily report'));
    await t.pumpAndSettle();
    expect(find.text(_l.capsulePermissions), findsOneWidget);
    expect(find.text(_l.capsuleSourceCode), findsNothing);
    expect(find.text(_l.capsuleOpen), findsOneWidget);
    await _tap(t, _l.capsuleEditInfo);
    await t.enterText(find.byType(EditableText).last, 'Daily');
    await t.pumpAndSettle();
    await _tap(t, _l.commonSave);
    expect(api.metadata, [('automation', 'Daily report', 'Daily', '', '')]);
  });
  testWidgets('source code only shows the current revision without running it', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleSourceCode);
    expect(t.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, 'server source');
    expect(find.byType(TRSelect<int>), findsNothing);
    expect(find.text(_l.capsuleRestore), findsNothing);
    await _tap(t, _l.windowClose);
    expect(api.writes, isEmpty);
  });
  testWidgets('source and history open a read-only review of the selected revision', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleSourceCode);
    expect(
      t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, _l.reviewSourceOpen)).disclosure,
      isFalse,
    );
    await _tap(t, _l.reviewSourceOpen);
    expect(find.byType(TRSplitView), findsOneWidget);
    expect(find.text(_l.reviewSourceDiff), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, _l.windowClose);
    await _menu(t, _l.capsuleHistory);
    t.widget<TRSelect<int>>(find.byType(TRSelect<int>)).onValueChange!(1);
    await t.pumpAndSettle();
    await _tap(t, _l.reviewSourceCompare);
    expect(find.text('Counter · #2 → #1'), findsOneWidget);
    expect(find.text(_l.reviewSourceDiff), findsOneWidget);
    await _tap(t, 'view.js');
    expect(t.widget<TRCopyButton>(find.byType(TRCopyButton)).value, 'old source');
    expect(api.writes, isEmpty);
  });
  test('metadata uses optimistic concurrency and sends explicit clears without execution', () async {
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test', token: 'test'),
      client: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/capsules/counter/manage');
        expect(request.headers.containsKey('x-unum-capsule-execution'), isFalse);
        expect(jsonDecode(request.body), {
          'op': 'metadata',
          'revision': 2,
          'generation': 7,
          'title': 'Counter',
          'description': '',
          'icon': '',
          'color': '',
        });
        return http.Response('{"id":"counter","revision":3,"title":"Counter"}', 200);
      }),
    );
    final item = PodSummary.fromJson({
      'id': 'counter',
      'revision': 2,
      'title': 'Counter',
      'generation': 7,
      'description': 'Count',
      'icon': 'timer',
      'color': 'pink',
    });
    expect((item.description, item.icon, item.color), ('Count', 'timer', 'pink'));
    final cleared = await api.updatePodMetadata(
      item,
      title: item.title,
      description: '',
      icon: '',
      color: '',
    );
    expect((cleared.description, cleared.icon, cleared.color), ('', '', ''));
  });
  test('export never transfers user state, identity, approval or revision', () {
    for (final body in [
      {'code': 'example'},
      {'code': 'example', 'description': 'Example note', 'icon': 'book', 'color': 'pink'},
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
  testWidgets('import rejects invalid card metadata and ambiguous sources before consent', (t) async {
    final file = _FixtureFile('');
    final api = await _show(t, picked: file);
    for (final extra in [
      {'icon': 'unlisted'},
      {'color': 'unlisted'},
      {'description': 'a' * 121},
      {'description': 0},
      {
        'files': {'server.js': 'example'},
      },
    ]) {
      file.bytes = utf8.encode(
        jsonEncode({'format': 'unum-capsule-v1', 'title': 'Test', 'code': 'example', ...extra}),
      );
      await _pick(t);
      expect(find.byType(TRAlertDialog), findsNothing);
      expect(find.textContaining('valid UTF-8'), findsOneWidget);
    }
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
      'icon': 'wallet',
      'color': 'blue',
      'description': 'Track expenses',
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
    expect(find.textContaining(_l.capsuleImportWarning), findsOneWidget);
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
    await _menu(t, 'Delete', title: 'Updated');
    await _tap(t, 'Delete');
    expect(api.writes, [('delete', null, null)]);
  });
  testWidgets('compact metadata sheet guards drag, barrier and back, then saves exactly once', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = await _show(t);
    await _menu(t, _l.capsuleEditInfo);
    expect(find.byType(TRDrawer), findsOneWidget);
    await _chooseMark(t, 'color:teal');
    for (final dismiss in <Future<void> Function()>[
      () => t.tapAt(const Offset(4, 4)),
      () async {
        await t.binding.handlePopRoute();
      },
      () => t.drag(find.byKey(const ValueKey('tr-drawer-drag-handle')), const Offset(0, 460)),
    ]) {
      await dismiss();
      await t.pumpAndSettle();
      expect(find.text(_l.discardChanges), findsOneWidget);
      await _tap(t, _l.commonCancel);
      expect(find.byType(TRDrawer), findsOneWidget);
      expect(api.metadata, isEmpty);
    }
    await _tap(t, _l.commonSave);
    expect(api.metadata.single.$5, 'teal');
    expect(find.byType(TRDrawer), findsNothing);
  });
  testWidgets('metadata guards invalid drafts on outside click, Escape and Cancel', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleEditInfo);
    final draft = 'a' * 121;
    await t.enterText(find.byType(EditableText).last, draft);
    await t.pumpAndSettle();
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, _l.commonSave)).onPressed, isNull);

    await t.tapAt(const Offset(4, 4));
    await t.pumpAndSettle();
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonCancel);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonCancel);
    expect(t.widget<EditableText>(find.byType(EditableText).last).controller.text, draft);

    await _tap(t, _l.commonCancel);
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonDiscard);
    expect(find.byType(TREditor), findsNothing);
    expect(api.metadata, isEmpty);
  });
  testWidgets('search filters without editing and a new icon saves with the chosen color', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleEditInfo);
    final search = find.byWidgetPredicate((w) => w is TRIconButton && w.label == _l.capsuleSearchIcons);
    await t.ensureVisible(search);
    await t.pumpAndSettle();
    await t.tap(search);
    await t.pumpAndSettle();
    final field = find.byType(EditableText).last;
    await t.enterText(field, 'no match');
    await t.pumpAndSettle();
    expect(find.text(_l.capsuleNoResults), findsOneWidget);
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, _l.commonSave)).onPressed, isNull);
    await t.enterText(field, 'CAMERA');
    await t.pumpAndSettle();
    await _chooseMark(t, 'icon:camera');
    await _chooseMark(t, 'color:violet');
    expect(api.metadata, isEmpty);
    await _tap(t, _l.commonSave);
    expect(api.metadata.single.$4, 'camera');
    expect(api.metadata.single.$5, 'violet');
  });
  testWidgets('metadata guards appearance changes and closes directly after reverting', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleEditInfo);
    await _chooseMark(t, 'icon:timer');
    await t.pumpAndSettle();
    await _tap(t, _l.commonCancel);
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonCancel);
    await _chooseMark(t, 'icon:');
    await t.pumpAndSettle();
    await _tap(t, _l.commonCancel);
    expect(find.text(_l.discardChanges), findsNothing);
    expect(find.byType(TREditor), findsNothing);
    expect(api.metadata, isEmpty);
  });
  testWidgets('duplicate protects raw and invalid names but allows the original name', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleDuplicate);
    await _tap(t, _l.commonCancel);
    expect(find.byType(TREditor), findsNothing);

    await _menu(t, _l.capsuleDuplicate);
    final field = find.byType(EditableText);
    await t.enterText(field, ' Counter ');
    await t.pumpAndSettle();
    await _tap(t, _l.commonCancel);
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonCancel);
    await t.enterText(field, '  ');
    await t.pumpAndSettle();
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, _l.commonDuplicate)).onPressed, isNull);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.text(_l.discardChanges), findsOneWidget);
    await _tap(t, _l.commonDiscard);
    expect(api.writes, isEmpty);

    await _menu(t, _l.capsuleDuplicate);
    await t.showKeyboard(field);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(api.writes, [('duplicate', 'Counter', null)]);
  });
  testWidgets('metadata and source-only duplicate use the selected summary; deletion requires confirmation', (
    t,
  ) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleEditInfo);
    await t.enterText(find.byType(EditableText).first, '  Renamed  ');
    await t.enterText(find.byType(EditableText).last, 'a' * 121);
    await t.pumpAndSettle();
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, _l.commonSave)).onPressed, isNull);
    await t.enterText(find.byType(EditableText).last, '  Daily count  ');
    await _chooseMark(t, 'icon:timer');
    await _chooseMark(t, 'color:teal');
    await t.pumpAndSettle();
    expect(find.text('Daily count'), findsOneWidget);
    await _tap(t, _l.commonSave);
    expect(api.metadata, [('counter', 'Renamed', 'Daily count', 'timer', 'teal')]);
    await _menu(t, 'Duplicate source only');
    await t.enterText(find.byType(EditableText), ' Copy ');
    await t.pumpAndSettle();
    await _tap(t, 'Duplicate');
    await _menu(t, 'Delete');
    await _tap(t, 'Cancel');
    expect(api.writes, [('duplicate', 'Copy', null)]);
    await _menu(t, 'Delete');
    await _tap(t, 'Delete');
    expect(api.writes.last, ('delete', null, null));
    expect(api.reads, 8);
  });
  testWidgets('restore stops if the current revision changed during history review', (t) async {
    final api = await _show(t);
    await _menu(t, _l.capsuleHistory);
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
    await _menu(t, _l.capsuleHistory);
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
    expect(find.text(_l.capsuleRestoreWarning), findsOneWidget);
    expect(find.textContaining('current data and permissions'), findsOneWidget);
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
        final importAction = t
            .widget<SettingsPage>(find.byType(SettingsPage))
            .pattern
            .actions
            .singleWhere((action) => action.label == _l.capsuleImport);
        expect(importAction.label, 'Import capsule (.json)');
        importAction.onPressed!();
        await t.pumpAndSettle();
        expect(find.text('Import “例”?'), findsOneWidget);
        expect(find.textContaining('Tools provided:'), findsNothing);
        expect(find.textContaining(_l.reviewNewBrowser), findsOneWidget);
        expect(api.imports, isEmpty);
        await _tap(t, action);
        if (action == 'Cancel') expect(api.imports, isEmpty);
      }
      expect(api.imports, [json]);
      expect(api.reads, 3);
    });
  }
}
