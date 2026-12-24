import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';
import 'package:unum_app/src/pages/local_server_settings.dart';
import 'package:unum_app/src/session.dart';

class _TestServer extends LocalServer {
  _TestServer(this.browserBundled);
  @override
  final bool browserBundled;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (!Platform.environment.containsKey('UNUM_SCREENSHOTS')) return;
    final manifest = jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
    for (final family in manifest) {
      final loader = FontLoader(family['family']);
      for (final font in family['fonts']) {
        loader.addFont(rootBundle.load(font['asset']));
      }
      await loader.load();
    }
  });
  for (final width in [390.0, 1280.0]) {
    for (final dark in [false, true]) {
      testWidgets('desktop host controls at $width, dark=$dark', (t) async {
        await t.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final key = GlobalKey();
        Future<void> capture(String name) async {
          final out = Platform.environment['UNUM_SCREENSHOTS'];
          if (out != null) {
            final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            await t.runAsync(() async {
              final frame = await boundary.toImage();
              final bytes = await frame.toByteData(format: ui.ImageByteFormat.png);
              final size = width < 600 ? 'mobile' : 'desktop';
              final scheme = dark ? 'dark' : 'light';
              await File('$out/$name-$size-$scheme.png').writeAsBytes(bytes!.buffer.asUint8List());
              frame.dispose();
            });
          }
        }

        Future<void> render(Widget child, String name) async {
          await t.pumpWidget(
            RepaintBoundary(
              key: key,
              child: MaterialApp(
                localizationsDelegates: appDelegates,
                theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
                home: child,
              ),
            ),
          );
          await t.pumpAndSettle();
          await capture(name);
        }

        bool start = false;
        await render(
          ConnectPage(
            onLocal: () async {
              start = true;
            },
            onConnect: (_, _) async {
              fail('unexpected remote connection');
            },
          ),
          'connect',
        );
        await t.tap(find.text('Run a server on this computer'));
        expect(start, isTrue);
        final bundled = width > 600;
        final session = AppSession(localServer: _TestServer(bundled));
        await render(
          Scaffold(
            body: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: LocalServerSettings(session: session),
              ),
            ),
          ),
          'server',
        );
        expect(t.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
        final backend = find.byType(TRSelect<BrowserBackend>);
        expect(t.widget<TRSelect<BrowserBackend>>(backend).inlineValue, isTrue);
        final l = t.element(backend).l10n;
        expect(find.text(l.desktopShareHint), findsOneWidget);
        expect(find.text(l.desktopRestartHint), findsOneWidget);
        expect(find.widgetWithText(TRNavigationRow, l.desktopShareHint), findsNothing);
        final button = find.widgetWithText(TRButton, 'Save and restart server');
        expect(t.widget<TRButton>(button).onPressed, isNull);
        expect(find.byType(EditableText), findsNothing);
        await t.tap(find.text('Disabled'));
        await t.pumpAndSettle();
        expect(find.text('Bundled browser'), bundled ? findsOneWidget : findsNothing);
        await capture('server-options');
        if (bundled) {
          await t.tap(find.text('Bundled browser'));
          await t.pumpAndSettle();
          expect(t.widget<TRButton>(button).onPressed, isNotNull);
          expect(find.byType(EditableText), findsNothing);
          await t.tap(find.text('Bundled browser'));
          await t.pumpAndSettle();
        }
        await t.tap(find.text('External Chrome'));
        await t.pumpAndSettle();
        expect(t.widget<TRButton>(button).onPressed, isNull);
        await t.enterText(find.byType(EditableText), 'https://localhost:9222');
        await t.pumpAndSettle();
        expect(t.widget<TRButton>(button).onPressed, isNull);
        await t.enterText(find.byType(EditableText), 'http://localhost:9222');
        await t.pumpAndSettle();
        expect(t.widget<TRButton>(button).onPressed, isNotNull);
        await capture('server-external');
      }, skip: !(Platform.isLinux || Platform.isWindows));
    }
  }
}
