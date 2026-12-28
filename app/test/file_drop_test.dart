import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/file_drop.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  testWidgets('native file drag respects bounds, conversation changes and secure entry', (tester) async {
    final names = <String>[];
    Future<void> show(String id, {bool enabled = true}) => tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Center(
          child: ChatFileDrop(
            enabled: enabled,
            conversation: (id, null),
            onFiles: (files) async {
              names.addAll(files.map((file) => file.name));
            },
            child: const SizedBox(width: 400, height: 400),
          ),
        ),
      ),
    );
    Future<void> event(String method, List<Object> args) async {
      // desktop_drop receives physical coordinates on Windows.
      if (Platform.isWindows && (method == 'entered' || method == 'updated')) {
        args = [for (final value in args) (value as double) * tester.view.devicePixelRatio];
      }
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
      await tester.pump();
    }

    bool active() => tester.widget<TRDropOverlay>(find.byType(TRDropOverlay)).visible;
    await show('a');
    await event('entered', [400.0, 200.0]);
    expect(active(), isTrue);
    await event('updated', [20.0, 200.0]);
    expect(active(), isFalse);
    await event('updated', [400.0, 200.0]);
    await show('b');
    expect(active(), isFalse);
    await event('performOperation', [File.fromUri(Directory.systemTemp.uri.resolve('stale.txt')).path]);
    expect(names, isEmpty);
    await event('entered', [400.0, 200.0]);
    await event('performOperation', [File.fromUri(Directory.systemTemp.uri.resolve('example.txt')).path]);
    expect(names, ['example.txt']);
    expect(active(), isFalse);
    await show('b', enabled: false);
    expect(tester.widget<DropTarget>(find.byType(DropTarget)).enable, isFalse);
    await event('entered', [400.0, 200.0]);
    await event('performOperation', [File.fromUri(Directory.systemTemp.uri.resolve('ignored.txt')).path]);
    expect(names, ['example.txt']);
  });
}
