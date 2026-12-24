import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/browser_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

import 'capture_fonts.dart';

class _Session extends Fake implements AppSession {
  _Session(this.api);
  @override
  final CoreApi api;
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
  testWidgets('loading matches default and empty links; creation validates before submit', (t) async {
    final api = _Profiles();
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: BrowserSettings(session: _Session(api))),
      ),
    );
    final l = t.element(find.byType(BrowserSettings)).l10n;
    final field = find.byType(TRTextField);
    final start = t.getRect(field);
    final logins = t.getRect(find.text(l.browserLogins));
    final add = find.widgetWithText(TRButton, l.browserAddProfile);
    expect(t.widget<TRButton>(add).onPressed, isNull);
    api.loaded.complete([const BrowserProfile('default')]);
    await t.pumpAndSettle();
    expect(t.getRect(field), start);
    expect(t.getRect(find.text(l.browserLogins)), logins);
    expect(find.text(l.browserNoLogins), findsOneWidget);
    expect(t.getRect(add).top - start.bottom, TRLayoutGap.group);
    expect(t.getRect(add).right, start.right);
    for (final text in [' ', ' default ', 'bad name', 'a' * 33, '프로필_1-研究', '𐐀' * 32]) {
      await t.enterText(find.byType(EditableText), text);
      await t.pumpAndSettle();
      final valid = text.startsWith('프로필') || text.startsWith('𐐀');
      expect(t.widget<TRButton>(add).onPressed != null, valid, reason: text);
      expect(t.widget<TRTextField>(field).errorText, switch (text) {
        ' default ' => l.browserNameTaken,
        ' ' => null,
        _ => valid ? null : l.browserNameHelp,
      });
    }
  });

  testWidgets('origin-only login keeps its port and appears once per surface', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    const origin = 'http://host.docker.internal:43310';
    final api = _Profiles()
      ..loaded.complete([
        const BrowserProfile('default', [ProfileLogin('id', origin, origin)]),
      ]);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: AppDensity(
          child: Scaffold(body: BrowserSettings(session: _Session(api))),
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

  testWidgets('the profile limit includes default and still permits management', (t) async {
    final api = _Profiles();
    api.loaded.complete([
      const BrowserProfile('default'),
      for (var i = 1; i < 32; i++) BrowserProfile('Work-$i'),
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
    expect(find.text(l.browserAddProfile), findsNothing);
    expect(find.byIcon(LucideIcons.pencil), findsNWidgets(31));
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
          const BrowserProfile('default'),
          BrowserProfile(name, [ProfileLogin('one', login, origin)]),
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
                child: Scaffold(body: BrowserSettings(session: _Session(api))),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = t.element(find.byType(BrowserSettings)).l10n;
        final label = t.getRect(find.text(name));
        expect(label.left, t.getRect(find.text('default')).left);
        expect(label.right, lessThan(t.getRect(find.byIcon(LucideIcons.pencil)).left));
        expect(t.getCenter(find.byIcon(LucideIcons.pencil)).dy, closeTo(label.center.dy, 1));
        if (mobile) expect(label.height, greaterThan(t.getSize(find.text('default')).height));
        await _capture(t, key, 'long-$variant');
        for (final (action, step, warning) in [
          (l.commonDelete, 'delete', l.browserDeleteWarning),
          (l.browserUnlink, 'disconnect', l.browserUnlinkWarning),
          (l.browserResetAction, 'reset', l.browserResetWarning),
        ]) {
          final target = mobile && step == 'disconnect' ? find.byIcon(LucideIcons.unlink) : find.text(action);
          await t.ensureVisible(target);
          await t.pumpAndSettle();
          await t.tap(target);
          await t.pumpAndSettle();
          expect(find.textContaining(warning), findsOneWidget);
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
        var profile = 'Studio';
        var linked = true;
        var active = true;
        final api = CoreApi(
          const CoreConfig(baseUrl: 'https://example.test'),
          client: MockClient((r) async {
            const base = '/api/browser/profiles';
            if (r.method == 'GET') {
              expect(r.url.path, base);
              return http.Response(
                jsonEncode({
                  'names': ['default', profile],
                  'logins': {
                    profile: [
                      if (linked)
                        {'id': 'one', 'name': 'Studio account', 'origin': 'https://studio.example.org'},
                      {'id': 'two', 'name': 'Team account', 'origin': 'https://team.example.org'},
                    ],
                  },
                }),
                200,
              );
            }
            if (r.method == 'PUT') {
              expect(r.url.path, '$base/Studio');
              expect(jsonDecode(r.body), {'name': 'Work'});
              if (active) return http.Response('{"error":"browser profile in use"}', 409);
              profile = 'Work';
            } else {
              expect(r.method, 'DELETE');
              expect(r.url.path, '$base/Work/logins/one');
              expect(linked, isTrue);
              linked = false;
            }
            return http.Response('', 204);
          }),
        );
        final key = GlobalKey();
        Future<void> capture(String step) => _capture(t, key, '$step-$variant');

        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              localizationsDelegates: appDelegates,
              theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
              home: AppDensity(
                child: Scaffold(body: BrowserSettings(session: _Session(api))),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = t.element(find.byType(BrowserSettings)).l10n;
        expect(find.byIcon(LucideIcons.pencil), findsOneWidget);
        final unlink = mobile ? find.byIcon(LucideIcons.unlink) : find.text(l.browserUnlink);
        expect(unlink, findsNWidgets(2));
        await capture('linked');
        await t.enterText(find.byType(EditableText), 'Studio');
        await t.pumpAndSettle();
        expect(find.text(l.browserNameTaken), findsOneWidget);
        await capture('duplicate-create');
        await t.enterText(find.byType(EditableText), '');
        await t.pumpAndSettle();
        for (final inUse in [true, false]) {
          active = inUse;
          await t.tap(find.byIcon(LucideIcons.pencil));
          await t.pumpAndSettle();
          await t.enterText(find.byType(EditableText).last, 'a' * 33);
          await t.pumpAndSettle();
          expect(t.widget<TRButton>(find.widgetWithText(TRButton, l.homeRename)).onPressed, isNull);
          await t.enterText(find.byType(EditableText).last, 'default');
          await t.pumpAndSettle();
          expect(find.text(l.browserNameTaken), findsOneWidget);
          if (!inUse) await capture('duplicate');
          await t.enterText(find.byType(EditableText).last, 'Work');
          await t.pumpAndSettle();
          if (!inUse) await capture('rename');
          await t.tap(find.text(l.homeRename));
          await t.pumpAndSettle();
          if (inUse) expect(find.text(l.browserInUse), findsOneWidget);
        }
        expect(find.text('Work'), findsOneWidget);
        expect(find.text('Work\nhttps://studio.example.org'), findsOneWidget);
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
