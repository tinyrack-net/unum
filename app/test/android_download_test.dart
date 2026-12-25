import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer.dart';

import 'viewer_layout_test.dart' show open;

void main() {
  final android = TargetPlatformVariant.only(TargetPlatform.android);
  const channel = MethodChannel('net.tinyrack.unum/download');
  final header = find.byType(TRPaneHeader);
  Finder command(IconData icon) => find.descendant(of: header, matching: find.byIcon(icon));
  for (final width in [320.0, 412.0]) {
    testWidgets('Android keeps download visible and secondary commands together at $width', (t) async {
      final data = utf8.encode('안녕하세요');
      var reads = 0;
      final file = FileSource('한글 파일 이름이 길어도 원래 이름 그대로.txt', () async {
        reads++;
        return data;
      }, mime: 'text/plain');
      final calls = <MethodCall>[];
      final result = Completer<bool>();
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return result.future;
      });
      await open(t, [file], width);
      await t.pumpAndSettle();
      final download = command(LucideIcons.download);
      final more = command(LucideIcons.ellipsis);
      expect(download.hitTestable(), findsOneWidget);
      final target = t.getCenter(download);
      final secondary = t.getCenter(more);
      expect(target.dx, greaterThan(secondary.dx));
      await t.tap(download);
      await t.pump();
      expect(calls.single.method, 'save');
      expect(calls.single.arguments, {'name': file.name, 'mime': 'text/plain', 'bytes': data});
      expect(reads, 1);
      expect(t.getCenter(more), secondary);
      await t.tapAt(target);
      await t.pump();
      expect(calls, hasLength(1));
      result.complete(false);
      await t.pumpAndSettle();
      expect(t.getCenter(download), target);
      await t.tap(more);
      await t.pumpAndSettle();
      for (final label in ['Share', 'File information', 'Open in another app']) {
        expect(find.text(label), findsOneWidget);
      }
      await t.tap(find.text('File information'));
      await t.pumpAndSettle();
      expect(find.byType(TRDrawer), findsOneWidget);
    }, variant: android);
  }
  testWidgets('Android saves unsupported files as originals without opening them', (t) async {
    final bytes = Uint8List.fromList([0, 255, 3, 0, 252]);
    final file = FileSource.memory('build.apk', bytes);
    final calls = <MethodCall>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    await open(t, [file], 390);
    await t.pumpAndSettle();
    await t.tap(command(LucideIcons.download));
    await t.pumpAndSettle();
    expect(calls.single.arguments['bytes'], bytes);
    expect(calls.single.arguments['name'], 'build.apk');
    await t.tap(command(LucideIcons.ellipsis));
    await t.pumpAndSettle();
    expect(find.text('Open in another app'), findsNothing);
  }, variant: android);
  testWidgets('a failed save releases the button for retry and never exports preview bytes', (t) async {
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    var reads = 0;
    final file = FileSource('large.txt', () async {
      reads++;
      return bytes;
    }, size: 100 * 1024 * 1024);
    final calls = <MethodCall>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length == 1) throw PlatformException(code: 'write_failed');
      return true;
    });
    await open(t, [file], 390);
    await t.pumpAndSettle();
    expect(reads, 0);
    final download = command(LucideIcons.download);
    final position = t.getCenter(download);
    for (var i = 0; i < 2; i++) {
      await t.tap(download);
      await t.pumpAndSettle();
      expect(calls[i].arguments['bytes'], bytes);
      expect(t.getCenter(download), position);
    }
    expect(reads, 2);
  }, variant: android);
  testWidgets('restricted file exposes neither download nor share', (t) async {
    await open(t, [
      FileSource('no.txt', () async => [65], canExport: false),
    ], 390);
    await t.pumpAndSettle();
    expect(find.byIcon(LucideIcons.download), findsNothing);
    expect(find.byIcon(LucideIcons.share), findsNothing);
    expect(command(LucideIcons.info), findsOneWidget);
  }, variant: android);
}
