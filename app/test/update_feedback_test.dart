import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/update_release.dart';
import 'package:unum_app/src/device/updates.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  Future<BuildContext> mount(WidgetTester tester, DeviceFeatures device) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: TRFeedbackRegion(
          semanticLabel: 'Notifications',
          child: Scaffold(body: UpdateRow(device: device)),
        ),
      ),
    );
    return tester.element(find.byType(UpdateRow));
  }

  testWidgets('manual check joins automatic request and reports its result', (tester) async {
    final device = DeviceFeatures.inert();
    final context = await mount(tester, device);
    final result = Completer<UpdateRelease?>();
    int requests = 0;
    Future<void> check(bool manual) => runUpdateCheck(
      context,
      device,
      manual: manual,
      detect: () async => UpdateTarget.appImage,
      lookup: (_) {
        requests++;
        return result.future;
      },
    );
    final pending = check(false);
    await tester.pump();
    expect(find.text('Checking for updates…'), findsOneWidget);
    await check(true);
    result.complete(null);
    await pending;
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.text('No updates available.'), findsOneWidget);
    expect(find.text('Check for updates'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.text('No updates available.'), findsNothing);
    await check(false);
    await tester.pumpAndSettle();
    expect(find.text('No updates available.'), findsNothing);
    await runUpdateCheck(context, device, manual: true, detect: () async => throw Exception());
    await tester.pumpAndSettle();
    expect(find.text(context.l10n.updateCheckFailed), findsOneWidget);
    expect(find.text(context.l10n.routerRetry), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final stage in ['shutdown', 'install', 'restart', 'rollback']) {
    testWidgets('native $stage failure offers a manual retry', (tester) async {
      final device = DeviceFeatures.inert();
      final context = await mount(tester, device);
      final l = context.l10n;
      showUpdateFailure(context, device, stage);
      await tester.pumpAndSettle();
      final message = switch (stage) {
        'shutdown' => l.updateShutdownFailed,
        'install' => l.updateInstallFailed,
        'restart' => l.updateRestartFailed,
        _ => l.updateRollbackFailed,
      };
      expect(find.text(message), findsOneWidget);
      expect(find.text(l.routerRetry), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final stage in ['download', 'verify', 'install']) {
    testWidgets('manual $stage failure dismisses progress and restores update row', (tester) async {
      final device = DeviceFeatures.inert();
      final context = await mount(tester, device);
      final l = context.l10n;
      final finish = Completer<void>();
      final file = _Download();
      final pending = runUpdateCheck(
        context,
        device,
        manual: true,
        detect: () async => UpdateTarget.windowsSetup,
        lookup: (_) async => UpdateRelease('2.0.0', Uri.parse('https://example.org/fixture'), 1, 'x'),
        fetch: (_, _, progress) async {
          progress(stage == 'download' ? 42 : 100);
          if (stage == 'install') return file;
          await finish.future;
          throw Exception();
        },
        apply: (_, _, _) async {
          await finish.future;
          throw Exception();
        },
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text(l.updateInstallRestart));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      final progress = switch (stage) {
        'download' => l.updateProgress(42),
        'verify' => l.updateVerifying,
        _ => l.updatePreparingRestart,
      };
      expect(find.text(progress), findsOneWidget);
      // Neither Escape nor the backdrop may hide a running update.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.tapAt(const Offset(4, 4));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(progress), findsOneWidget);
      finish.complete();
      await pending;
      await tester.pumpAndSettle();
      final message = switch (stage) {
        'download' => l.updateDownloadFailed,
        'verify' => l.updateVerifyFailed,
        _ => l.updateInstallFailed,
      };
      expect(find.text(message), findsOneWidget);
      expect(find.text(progress), findsNothing);
      expect(find.text(l.updateCheck), findsOneWidget);
      expect(file.deleted, stage == 'install');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a download that fails at once leaves no progress dialog', (tester) async {
    final device = DeviceFeatures.inert();
    final context = await mount(tester, device);
    final l = context.l10n;
    final pending = runUpdateCheck(
      context,
      device,
      manual: true,
      detect: () async => UpdateTarget.windowsSetup,
      lookup: (_) async => UpdateRelease('2.0.0', Uri.parse('https://example.org/fixture'), 1, 'x'),
      fetch: (_, _, _) => throw Exception(),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.updateInstallRestart));
    await tester.pumpAndSettle();
    await pending;
    await tester.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsNothing);
    expect(find.text(l.updateDownloadFailed), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _Download extends Fake implements File {
  bool deleted = false;

  @override
  Directory get parent => _Folder();

  @override
  Future<bool> exists() async => !deleted;

  @override
  Future<File> delete({bool recursive = false}) async {
    deleted = true;
    return this;
  }
}

class _Folder extends Fake implements Directory {
  @override
  String get path => 'unum-update-test';

  @override
  Future<Directory> delete({bool recursive = false}) async => this;
}
