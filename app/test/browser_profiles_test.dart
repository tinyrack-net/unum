import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/browser_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

import 'capture_fonts.dart';

class _Session extends Fake implements AppSession {
  @override
  bool get isDemo => false;

  _Session(this.api);
  @override
  final CoreApi api;
  @override
  final settingsExits = SettingsExits();
}

Future<void> _capture(WidgetTester t, GlobalKey key, String step) async {
  final out = Platform.environment['BROWSER_PROFILE_CAPTURES'];
  if (out == null) return;
  final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await t.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$out/$step.png').writeAsBytes(data!.buffer.asUint8List());
  });
}

class _Profiles extends Fake implements CoreApi {
  final loaded = Completer<List<BrowserProfile>>();
  @override
  Future<List<BrowserProfile>> browserProfiles() => loaded.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  testWidgets('creation keeps the name field in place and validates before submit', (t) async {
    final api = _Profiles();
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: BrowserSettings(session: _Session(api), creating: true)),
      ),
    );
    final l = t.element(find.byType(BrowserSettings)).l10n;
    final field = find.byType(TRTextField).first;
    final start = t.getRect(field);
    final add = find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.browserAddProfile);
    expect(t.widget<TRIconButton>(add).onPressed, isNull);
    api.loaded.complete([const BrowserProfile('default', 'default')]);
    await t.pumpAndSettle();
    expect(t.getRect(field), start);
    for (final text in [' ', ' default ', 'a' * 33, 'My work', '프로필_1-研究', '𐐀' * 32]) {
      await t.enterText(find.byType(EditableText).first, text);
      await t.pumpAndSettle();
      final valid = text == 'My work' || text.startsWith('프로필') || text.startsWith('𐐀');
      expect(t.widget<TRIconButton>(add).onPressed != null, valid, reason: text);
      expect(t.widget<TRTextField>(field).errorText, switch (text) {
        ' default ' => l.browserNameTaken,
        ' ' => null,
        _ => valid ? null : l.browserNameHelp,
      });
    }
    await t.enterText(find.byType(EditableText).last, '가' * 1001);
    await t.pumpAndSettle();
    expect(t.widget<TRIconButton>(add).onPressed, isNull);
    await t.enterText(find.byType(EditableText).last, '가' * 1000);
    await t.pumpAndSettle();
    expect(t.widget<TRIconButton>(add).onPressed, isNotNull);
  });

  testWidgets('a description is edited in place and every profile can be deleted', (t) async {
    final session = Scenario.find('browser.work')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: TRFeedbackRegion(
            semanticLabel: 'Status',
            child: BrowserSettings(session: session, profile: 'research'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    final save = find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave);
    final remove = find.ancestor(
      of: find.text(l.browserDeleteAction),
      matching: find.byType(TRNavigationRow),
    );
    expect(t.widget<TRIconButton>(save).onPressed, isNull);
    await t.enterText(find.byType(EditableText).last, ' Papers and journals ');
    await t.pumpAndSettle();
    // Unsaved edits lock the immediate actions and guard leaving.
    expect(t.widget<TRNavigationRow>(remove).onPressed, isNull);
    final leaving = session.settingsExits.check(SettingsDraft.browserProfile);
    await t.pumpAndSettle();
    expect(find.text(l.discardChanges), findsOneWidget);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(await leaving, isFalse);
    await t.tap(save);
    await t.pumpAndSettle();
    expect(find.text('Papers and journals'), findsOneWidget);
    expect(find.text(l.instructionsSaved), findsOneWidget);
    expect(t.widget<TRIconButton>(save).onPressed, isNull);
    expect(t.widget<TRNavigationRow>(remove).onPressed, isNotNull);
    final saved = await session.api.browserProfiles();
    expect(saved.singleWhere((p) => p.name == '연구').description, 'Papers and journals');
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
    for (final p in await session.api.browserProfiles()) {
      await session.api.deleteBrowserProfile(p.id);
    }
    expect(await session.api.browserProfiles(), isEmpty);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: BrowserSettings(key: UniqueKey(), session: session),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text(l.browserNewProfile), findsWidgets);
  });

  testWidgets('origin-only login keeps its port and appears once per surface', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    const origin = 'http://host.docker.internal:43310';
    final api = _Profiles()
      ..loaded.complete([
        const BrowserProfile('default', 'default', [
          ProfileLogin('id', origin, [origin]),
        ]),
      ]);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: AppDensity(
          child: Scaffold(
            body: BrowserSettings(session: _Session(api), profile: 'default'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining(origin), findsOneWidget);
    final address = find.text(origin);
    expect(t.getRect(address).top, greaterThanOrEqualTo(t.getRect(find.text('default').last).bottom));
    final paragraph = t.renderObject<RenderParagraph>(address);
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(
      paragraph
          .getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: origin.length))
          .map((box) => box.top)
          .toSet(),
      hasLength(1),
    );
    await t.tap(find.byIcon(LucideIcons.unlink));
    await t.pumpAndSettle();
    final prompt = t.widget<Text>(find.textContaining('Login:')).data!;
    expect(origin.allMatches(prompt), hasLength(1));
    expect(prompt, contains('default'));
  });

  testWidgets('browser collection loads counts without exposing login details or an inline form', (t) async {
    final api = _Profiles();
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: BrowserSettings(session: _Session(api))),
      ),
    );
    final l = t.element(find.byType(BrowserSettings)).l10n;
    expect(find.byIcon(LucideIcons.plus), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text(l.browserLoginCount(0)), findsNothing);
    api.loaded.complete(const [
      BrowserProfile('default', 'default', [], 'Everyday sites'),
      BrowserProfile('Work', 'Work', [
        ProfileLogin('1', 'Private login', ['https://example.org']),
      ]),
    ]);
    await t.pumpAndSettle();
    expect(find.text('Everyday sites · ${l.browserLoginCount(0)}'), findsOneWidget);
    expect(find.textContaining(l.commonDefault), findsNothing);
    expect(find.text(l.browserLoginCount(1)), findsOneWidget);
    expect(find.text('Private login'), findsNothing);
    expect(find.text(l.browserClearAction), findsNothing);
    expect(find.text(l.browserResetAction), findsNothing);
    expect(find.byType(EditableText), findsNothing);
  });

  testWidgets('the profile limit still permits management', (t) async {
    final api = _Profiles();
    api.loaded.complete([
      const BrowserProfile('default', 'default'),
      for (var i = 1; i < 32; i++) BrowserProfile('Work-$i', 'Work-$i'),
    ]);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: BrowserSettings(session: _Session(api))),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    expect(find.text(l.browserProfileLimit), findsOneWidget);
    expect(find.text('Work-31'), findsOneWidget);
    expect(find.text(l.browserLoginCount(0)), findsNWidgets(32));
    expect(find.text(l.browserResetAction), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: BrowserSettings(session: _Session(api), creating: true)),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    expect(find.text(l.browserProfileLimit), findsOneWidget);
  });

  testWidgets('clear keeps the selected profile linked; reset disconnects its logins', (t) async {
    final session = Scenario.find('browser.work')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: TRFeedbackRegion(
            semanticLabel: 'Status',
            child: BrowserSettings(session: session, profile: 'work'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(BrowserSettings)).l10n;
    for (final action in [l.browserClearAction, l.browserResetAction]) {
      await t.ensureVisible(find.text(action));
      await t.pumpAndSettle();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      await t.tap(find.text(action).last);
      await t.pumpAndSettle();
      final clear = action == l.browserClearAction;
      expect(find.text('사내 문서'), clear ? findsOneWidget : findsNothing);
      expect(find.text(l.browserNoLogins), clear ? findsNothing : findsOneWidget);
      expect(find.text(clear ? l.browserClearDone : l.browserResetDone), findsOneWidget);
      await t.pump(const Duration(seconds: 6));
      await t.pumpAndSettle();
    }
  });

  for (final mobile in [false, true]) {
    for (final locale in AppLocalizations.supportedLocales) {
      final variant = '${mobile ? 'mobile' : 'desktop'}-${locale.languageCode}';
      testWidgets('long profile, login and confirmation targets · $variant', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = mobile ? const Size(320, 720) : const Size(1280, 800);
        addTearDown(t.view.reset);
        final api = _Profiles();
        final name = 'W' * 32;
        final login = 'Studio account for the research team';
        final origin = 'https://research-studio.accounts.example.org';
        api.loaded.complete([
          const BrowserProfile('default', 'default'),
          BrowserProfile('wide', name, [
            ProfileLogin('one', login, [origin]),
          ]),
        ]);
        final key = GlobalKey();
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              locale: locale,
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: mobile ? TinyrackTheme.dark() : TinyrackTheme.light(),
              home: AppDensity(
                child: Scaffold(
                  body: BrowserSettings(session: _Session(api), profile: 'wide'),
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = t.element(find.byType(BrowserSettings)).l10n;
        expect(find.text(name), findsNWidgets(2));
        expect(find.text(login), findsOneWidget);
        expect(find.text(origin), findsOneWidget);
        final left = t.getTopLeft(find.text(l.commonName)).dx;
        for (final label in [
          login,
          origin,
          l.browserClearAction,
          l.browserResetAction,
          l.browserDeleteAction,
        ]) {
          expect(t.getTopLeft(find.text(label)).dx, left, reason: label);
        }
        await _capture(t, key, 'long-$variant');
        for (final (action, step, warning) in [
          (l.browserDeleteAction, 'delete', l.browserDeleteWarning),
          (l.browserUnlink, 'disconnect', l.browserUnlinkWarning),
          (l.browserClearAction, 'clear', l.browserClearWarning),
          (l.browserResetAction, 'reset', l.browserResetWarning),
        ]) {
          final target = mobile && step == 'disconnect' ? find.byIcon(LucideIcons.unlink) : find.text(action);
          await t.ensureVisible(target);
          await t.pumpAndSettle();
          await t.tap(target);
          await t.pumpAndSettle();
          expect(find.textContaining(warning), findsOneWidget);
          if (step == 'reset') expect(find.text(l.browserResetTitle(name)), findsOneWidget);
          if (step == 'clear') expect(find.text(l.browserClearTitle(name)), findsOneWidget);
          if (step == 'delete') expect(find.text(l.commonDeletePrompt(name)), findsOneWidget);
          if (step == 'disconnect') {
            expect(find.textContaining('${l.browserUnlinkDetails(login, name)}\n$origin'), findsOneWidget);
          }
          await _capture(t, key, '$step-$variant');
          await t.tap(find.text(l.commonCancel));
          await t.pumpAndSettle();
        }
      });
    }
    for (final dark in [false, true]) {
      final variant = '${mobile ? 'mobile' : 'desktop'}-${dark ? 'dark' : 'light'}';
      testWidgets('rename and disconnect one browser login · $variant', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
        addTearDown(t.view.reset);
        const id = '0f7d3c1e';
        var name = 'Studio';
        var description = '스튜디오 작업';
        var linked = true;
        var stale = true;
        final api = CoreApi(
          const CoreConfig(baseUrl: 'https://example.test'),
          client: MockClient((r) async {
            const base = '/api/browser/profiles';
            if (r.method == 'GET') {
              expect(r.url.path, base);
              return http.Response(
                jsonEncode([
                  {'id': 'other', 'name': 'default', 'description': '', 'logins': []},
                  {
                    'id': id,
                    'name': name,
                    'description': description,
                    'logins': [
                      if (linked)
                        {
                          'id': 'one',
                          'name': 'Studio account',
                          'origins': ['https://studio.example.org', 'https://api.example.org'],
                        },
                      {
                        'id': 'two',
                        'name': 'Team account',
                        'origins': ['https://team.example.org'],
                      },
                    ],
                  },
                ]),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            if (r.method == 'PUT') {
              expect(r.url.path, '$base/$id');
              expect(jsonDecode(r.body), {
                'name': '회사 업무',
                'description': '회사 계정으로 쓰는 사이트',
                'previous_name': name,
                'previous_description': description,
              });
              if (stale) return http.Response('{"error":"browser profile changed"}', 409);
              name = '회사 업무';
              description = '회사 계정으로 쓰는 사이트';
            } else {
              expect(r.method, 'DELETE');
              expect(r.url.path, '$base/$id/logins/one', reason: 'a rename keeps the ID');
              expect(linked, isTrue);
              linked = false;
            }
            return http.Response('', 204);
          }),
        );
        final key = GlobalKey();
        Future<void> capture(String step) => _capture(t, key, '$step-$variant');

        final router = GoRouter(
          initialLocation: '/settings/browser/profiles/$id',
          routes: [
            GoRoute(
              path: '/settings/browser/profiles/:profile',
              builder: (_, state) => BrowserSettings(
                key: ValueKey(state.matchedLocation),
                session: _Session(api),
                profile: state.pathParameters['profile'],
              ),
            ),
          ],
        );
        addTearDown(router.dispose);
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp.router(
              routerConfig: router,
              locale: const Locale('ko'),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
              builder: (_, child) => AppDensity(
                child: Scaffold(
                  body: TRFeedbackRegion(semanticLabel: 'Status', child: child!),
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = t.element(find.byType(BrowserSettings)).l10n;
        final unlink = mobile ? find.byIcon(LucideIcons.unlink) : find.text(l.browserUnlink);
        expect(unlink, findsNWidgets(2));
        await capture('linked');
        final save = find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave);
        final nameField = find.byType(EditableText).first;
        await t.enterText(find.byType(EditableText).last, '회사 계정으로 쓰는 사이트');
        for (final conflict in [true, false]) {
          stale = conflict;
          await t.enterText(nameField, 'a' * 33);
          await t.pumpAndSettle();
          expect(t.widget<TRIconButton>(save).onPressed, isNull);
          await t.enterText(nameField, 'default');
          await t.pumpAndSettle();
          expect(find.text(l.browserNameTaken), findsOneWidget);
          if (!conflict) await capture('duplicate');
          await t.enterText(nameField, '회사 업무');
          await t.pumpAndSettle();
          if (!conflict) await capture('edited');
          await t.tap(save);
          await t.pumpAndSettle();
          expect(find.text(l.draftConflict), conflict ? findsOneWidget : findsNothing);
          if (conflict) expect(name, 'Studio', reason: 'neither field is saved');
        }
        await capture('saved');
        await t.pump(const Duration(seconds: 6));
        await t.pumpAndSettle();
        expect(find.text('회사 업무'), findsNWidgets(2));
        expect(find.text('https://studio.example.org\nhttps://api.example.org'), findsOneWidget);
        for (final cancel in [true, false]) {
          final button = unlink.first;
          await t.ensureVisible(button);
          await t.pumpAndSettle();
          await t.tap(button);
          await t.pumpAndSettle();
          expect(find.textContaining(l.browserUnlinkWarning), findsOneWidget);
          expect(linked, isTrue);
          if (!cancel) await capture('confirm-unlink');
          await t.tap(find.text(cancel ? l.commonCancel : l.browserUnlink).last);
          await t.pumpAndSettle();
        }
        expect(linked, isFalse);
        expect(find.text('Studio account'), findsNothing);
        expect(find.text('Team account'), findsOneWidget);
        await capture('unlinked');
      });
    }
  }
}
