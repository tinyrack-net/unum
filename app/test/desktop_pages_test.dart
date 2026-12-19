import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';
import 'package:unum_app/src/pages/local_server_settings.dart';
import 'package:unum_app/src/session.dart';

void main() {
  for (final width in [390.0, 1280.0]) {
    for (final dark in [false, true]) {
      testWidgets('desktop host controls at $width, dark=$dark', (t) async {
        await t.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final key = GlobalKey();
        Future<void> render(Widget child, String name) async {
          await t.pumpWidget(
            MaterialApp(
              localizationsDelegates: appDelegates,
              theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
              home: RepaintBoundary(key: key, child: child),
            ),
          );
          await t.pumpAndSettle();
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
        final session = AppSession();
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
        final button = find.widgetWithText(TRButton, 'Save and restart server');
        expect(t.widget<TRButton>(button).onPressed, isNull);
        await t.enterText(find.byType(EditableText), 'http://localhost:9222');
        await t.pumpAndSettle();
        expect(t.widget<TRButton>(button).onPressed, isNotNull);
      }, skip: !(Platform.isLinux || Platform.isWindows));
    }
  }
}
