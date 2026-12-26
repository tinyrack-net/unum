import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/prompts.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/developer_page.dart';
import 'package:unum_app/src/pages/system_prompts_page.dart';
import 'package:unum_app/src/session.dart';

class _Api implements CoreApi {
  _Api(this.calls, {required bool edited}) : state = edited ? demoPrompts() : resetDemoPrompts(demoPrompts());
  final List<String> calls;
  PromptJson state;
  ApiException? readFailure, resetFailure;
  Completer<void>? readGate, resetGate;

  @override
  Future<PromptBlocks> prompts() async {
    calls.add('read');
    await readGate?.future;
    if (readFailure case final e?) throw e;
    return PromptBlocks.fromJson(state);
  }

  @override
  Future<PromptBlocks> resetPrompts() async {
    calls.add('reset');
    await resetGate?.future;
    if (resetFailure case final e?) throw e;
    return PromptBlocks.fromJson(state = resetDemoPrompts(state));
  }

  @override
  Future<List<BrowserProfile>> browserProfiles() async => [BrowserProfile('default', 'default')];

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends AppSession {
  _Session({required this.edited}) : super.demo() {
    stage = AppStage.ready;
    config = const CoreConfig(baseUrl: 'https://unum.example', token: 'one');
    developer = true;
    activity.resources.reload = null;
  }
  final bool edited;
  final calls = <String>[];
  ApiException? disableFailure;
  @override
  late final _Api api = _Api(calls, edited: edited);

  @override
  Future<void> setDeveloper(bool enabled) async {
    calls.add('disable');
    if (disableFailure case final e?) throw e;
    developer = enabled;
    notifyListeners();
  }
}

late AppLocalizations l;

Future<_Session> _open(WidgetTester t, {bool edited = true}) async {
  final session = _Session(edited: edited);
  addTearDown(session.dispose);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: session,
          builder: (_, _) => DeveloperPage(session: session),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  l = lookupAppLocalizations(const Locale('en'));
  return session;
}

Finder get _toggle => find.text(l.developerHint);
Finder get _confirm => find.widgetWithText(TRButton, l.developerOffAction);
bool _switchedOn(WidgetTester t) =>
    t.widget<TRNavigationRow>(find.ancestor(of: _toggle, matching: find.byType(TRNavigationRow))).checked!;
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('browser control waits for an explicit profile', (t) async {
    await _open(t);
    final open = find.widgetWithText(TRButton, l.directBrowserOpen);
    await t.ensureVisible(open);
    expect(find.text(l.browserChooseProfile), findsOneWidget);
    expect(t.widget<TRButton>(open).onPressed, isNull);
  });

  testWidgets('default prompts turn off without a question or a reset', (t) async {
    final s = await _open(t, edited: false);
    expect(find.text(l.promptsHint), findsOneWidget);
    await _tap(t, _toggle);
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(s.calls, ['read', 'disable']);
    expect(s.developer, isFalse);
  });

  testWidgets('changed prompts ask first; cancel changes nothing', (t) async {
    final s = await _open(t);
    final before = s.api.state;
    await _tap(t, _toggle);
    expect(find.text(l.developerOffTitle), findsOneWidget);
    expect(find.text(l.developerOffWarning), findsOneWidget);
    await _tap(t, find.text(l.commonCancel));
    expect(s.calls, ['read']);
    expect(s.api.state, same(before));
    expect((s.developer, _switchedOn(t)), (true, true));
    // The next attempt reads and asks again.
    await _tap(t, _toggle);
    await _tap(t, _confirm);
    expect(s.calls, ['read', 'read', 'reset', 'disable']);
    expect(s.developer, isFalse);
    expect(promptsCustomized(PromptBlocks.fromJson(s.api.state).blocks), isFalse);
  });

  testWidgets('a failed read or reset keeps developer options on without replaying', (t) async {
    final s = await _open(t);
    s.api.readFailure = const ApiException(503, 'Read failed');
    await _tap(t, _toggle);
    expect(find.text('Read failed'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(s.calls, ['read']);
    s.api
      ..readFailure = null
      ..resetFailure = const ApiException(503, 'Reset failed');
    await _tap(t, _toggle);
    await _tap(t, _confirm);
    expect(find.text('Reset failed'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(s.calls, ['read', 'read', 'reset']);
    expect((s.developer, _switchedOn(t)), (true, true));
  });

  testWidgets('a failed disable shows the prompts as reset and needs no second question', (t) async {
    final s = await _open(t);
    s.disableFailure = const ApiException(503, 'Disable failed');
    await _tap(t, _toggle);
    await _tap(t, _confirm);
    expect(find.text('Disable failed'), findsOneWidget);
    expect((s.developer, _switchedOn(t)), (true, true));
    expect(promptsCustomized(s.queries.currentPrompts!.blocks), isFalse);
    s.disableFailure = null;
    await _tap(t, _toggle);
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(s.calls, ['read', 'reset', 'disable', 'read', 'disable']);
    expect(s.developer, isFalse);
  });

  testWidgets('repeated taps start one attempt', (t) async {
    final s = await _open(t);
    final read = s.api.readGate = Completer<void>();
    await t.tap(_toggle);
    await t.tap(_toggle, warnIfMissed: false);
    await t.pump();
    await t.tap(_toggle, warnIfMissed: false);
    expect(s.calls, ['read']);
    read.complete();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsOneWidget);
    final approve = t.widget<TRButton>(_confirm).onPressed!;
    approve();
    approve();
    await t.pumpAndSettle();
    expect(s.calls, ['read', 'reset', 'disable']);
  });

  for (final stage in ['read', 'question', 'reset']) {
    testWidgets('another login during the $stage is left alone', (t) async {
      final s = await _open(t);
      final gate = Completer<void>();
      if (stage == 'read') s.api.readGate = gate;
      if (stage == 'reset') s.api.resetGate = gate;
      await t.tap(_toggle);
      await t.pump();
      if (stage != 'read') {
        await t.pumpAndSettle();
        if (stage == 'reset') await t.tap(_confirm);
        await t.pump();
      }
      s
        ..config = const CoreConfig(baseUrl: 'https://unum.example', token: 'two')
        ..developer = true;
      gate.complete();
      await t.pumpAndSettle();
      if (stage == 'question') await _tap(t, _confirm);
      expect(s.calls, stage == 'reset' ? ['read', 'reset'] : ['read']);
      expect(s.developer, isTrue);
      expect(t.takeException(), isNull);
    });
  }

  test('only defaults in default order count as unchanged', () {
    final blocks = PromptBlocks.fromJson(resetDemoPrompts(demoPrompts())).blocks;
    expect(promptsCustomized(blocks), isFalse);
    expect(promptsCustomized([blocks.first.change(enabled: false), ...blocks.skip(1)]), isTrue);
    expect(promptsCustomized([blocks.first.change(content: 'x'), ...blocks.skip(1)]), isTrue);
    expect(promptsCustomized([...blocks.skip(1), blocks.first]), isTrue);
    expect(promptsCustomized([...blocks, const PromptBlock(id: 'mine', kind: 'custom')]), isTrue);
  });

  testWidgets('the demo resets its own prompts and only leaves the demo', (t) async {
    final session = Scenario.find('settings.developer')!.create();
    addTearDown(session.dispose);
    var left = 0;
    session.toggleDemo = () => left++;
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: DeveloperPage(session: session)),
      ),
    );
    await t.pumpAndSettle();
    await _tap(t, _toggle);
    await _tap(t, _confirm);
    expect(left, 1);
    final after = await session.api.prompts();
    expect((after.revision, promptsCustomized(after.blocks)), (2, false));
    expect((await session.api.resetPrompts()).revision, 2);
  });
}
