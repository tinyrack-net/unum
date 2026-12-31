import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:unum_app/src/connect/pair_flow.dart';
import 'package:unum_app/src/connect/qr_scanner.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

const _trusted = String.fromEnvironment(
  'UNUM_CONNECT_ORIGIN',
  defaultValue: 'https://connect.unum.tinyrack.net',
);

ConnectInvite _example({
  String? name = 'Home',
  String? direct = 'https://home.example',
  String relay = 'https://relay.example',
  bool remote = true,
  bool push = false,
}) => ConnectInvite.fromJson({
  'v': 1,
  'server_name': ?name,
  'server_id': '01234567-0123-4123-8123-012345678901',
  'invite_id': '01234567-0123-4123-8123-012345678902',
  'secret': base64Url.encode(List.filled(32, 7)).replaceAll('=', ''),
  'fingerprint': base64Url.encode(List.filled(32, 8)).replaceAll('=', ''),
  'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120,
  'direct_url': ?direct,
  'relay_url': relay,
  'remote': remote,
  'push': push,
});

Future<AppLocalizations> _show(WidgetTester t, {PairFlow? pair}) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: ConnectPage(onConnect: (_, _) async => fail('unexpected address submission'), onPair: pair),
    ),
  );
  await t.pumpAndSettle();
  return t.element(find.byType(ConnectPage)).l10n;
}

void _private(ConnectInvite invite) {
  for (final value in [invite.secret, invite.inviteId, 'unum://connect/']) {
    expect(find.textContaining(value, skipOffstage: false), findsNothing);
    expect(find.bySemanticsLabel(RegExp(RegExp.escape(value))), findsNothing);
  }
}

void main() {
  testWidgets('address only without pairing transport; reject misplaced links', (t) async {
    final l = await _show(t);
    expect(find.byType(ConnectQrScanner), findsNothing);
    expect(find.text(l.pairPaste), findsNothing);
    expect(find.text(l.pairScan), findsNothing);
    final invite = _example();
    await t.enterText(find.byType(EditableText), invite.toLink());
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text.isEmpty, isTrue);
    _private(invite);
  });

  testWidgets('mobile address submission preserves the existing direct login', (t) async {
    final calls = <String>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: ConnectPage(
          initialUrl: 'saved.example',
          onConnect: (url, current) async {
            if (current()) calls.add(url);
          },
          onPair: (_, _, _) => fail('unexpected pairing'),
        ),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(ConnectPage)).l10n;
    expect(find.byType(EditableText).hitTestable(), findsNothing);
    await t.tap(find.text(l.pairPhoneAddress));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text(l.authConnect));
    await t.tap(find.text(l.authConnect));
    await t.pumpAndSettle();
    expect(calls, ['https://saved.example']);
  });

  testWidgets('scanner result requires confirmation; cancel preserves address', (t) async {
    final l = await _show(t, pair: (_, _, _) => fail('unconfirmed pairing'));
    await t.tap(find.text(l.pairPhoneAddress));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'saved.example');
    final invite = _example();
    // Exercise the result boundary without ever starting the camera.
    t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite(invite);
    await t.pumpAndSettle();
    await t.tap(find.text(l.pairPhoneDetails));
    await t.pumpAndSettle();
    for (final value in [
      invite.serverId,
      invite.fingerprint,
      'https://home.example',
      'https://relay.example',
      l.connectRemote,
    ]) {
      expect(find.textContaining(value), findsOneWidget);
    }
    expect(find.text(l.connectPush), findsNothing);
    _private(invite);
    await t.ensureVisible(find.text(l.commonCancel));
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(find.text('saved.example'), findsOneWidget);
  });

  testWidgets('only a trusted remote-only scan requests access automatically, once', (t) async {
    final done = Completer<void>();
    var requests = 0;
    final l = await _show(
      t,
      pair: (invite, endpoint, claimed) {
        requests++;
        expect(endpoint.host, Uri.parse(_trusted).host);
        return (done: done.future, cancel: () => done.complete());
      },
    );
    expect(find.byType(EditableText).hitTestable(), findsNothing);
    expect(find.text(l.pairPhoneHint), findsOneWidget);
    expect(t.getTopLeft(find.text(l.pairScan)).dy, lessThan(t.getTopLeft(find.text(l.pairPaste)).dy));
    for (final invite in [
      _example(direct: null),
      _example(relay: _trusted),
      _example(direct: null, relay: _trusted, push: true),
      _example(direct: null, relay: _trusted, name: null),
    ]) {
      t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite(invite);
      await t.pumpAndSettle();
      expect(requests, 0);
      expect(find.text(l.pairConfirm), findsOneWidget);
      await t.ensureVisible(find.text(l.commonCancel));
      await t.tap(find.text(l.commonCancel));
      await t.pumpAndSettle();
    }
    final scan = t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite;
    final invite = _example(direct: null, relay: _trusted);
    scan(invite);
    scan(invite);
    await t.pumpAndSettle();
    expect(requests, 1);
    expect(find.text(l.pairConnecting), findsOneWidget);
    expect(find.text(l.pairConfirm), findsNothing);
    _private(invite);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(done.isCompleted, isTrue);
    t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onExpired!();
    await t.pumpAndSettle();
    expect(find.text(l.pairPhoneExpired), findsOneWidget);
  });

  test('reject plaintext and redirect parameters before selecting a route', () {
    for (final relay in ['http://relay.example', 'ws://relay.example', 'https://relay.example/?next=other']) {
      expect(() => _example(relay: relay), throwsFormatException);
    }
  });

  testWidgets('relay-only invite requires consent and cannot replay a failed handoff', (t) async {
    final invite = _example(direct: null, relay: 'https://relay.example:9443/');
    final targets = <Uri>[];
    final l = await _show(
      t,
      pair: (_, endpoint, _) {
        targets.add(endpoint);
        throw StateError('$endpoint ${invite.toLink()} ${invite.secret}');
      },
    );
    void scan() => t
        .widget<ConnectQrScanner>(find.byType(ConnectQrScanner))
        .onInvite(ConnectInvite.parse(invite.toLink()));
    scan();
    await t.pumpAndSettle();
    expect(find.textContaining('https://relay.example:9443'), findsOneWidget);
    expect(targets, isEmpty);
    await t.ensureVisible(find.text(l.pairConfirm));
    await t.tap(find.text(l.pairConfirm));
    await t.pumpAndSettle();
    expect(
      targets.single.toString(),
      'wss://relay.example:9443/v1/pair/${invite.serverId}/${invite.inviteId}/device',
    );
    expect(find.text(l.pairPhoneFailure), findsOneWidget);
    _private(invite);
    scan();
    await t.pumpAndSettle();
    expect(find.text(l.pairPhoneUsed), findsOneWidget);
    expect(find.text(l.pairConfirm), findsNothing);
    expect(targets, hasLength(1));
    _private(invite);
  });

  testWidgets('direct claim displays device digest; cancellation ignores late results', (t) async {
    final invite = _example(direct: 'https://home.example:8443/', remote: false, push: true);
    final done = Completer<void>();
    late void Function(String) claimed;
    Uri? target;
    var cancellations = 0;
    final l = await _show(
      t,
      pair: (_, endpoint, onClaimed) {
        target = endpoint;
        claimed = onClaimed;
        return (
          done: done.future,
          cancel: () {
            cancellations++;
          },
        );
      },
    );
    await t.tap(find.text(l.pairPhoneAddress));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'saved.example');
    t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite(invite);
    await t.pumpAndSettle();
    expect(target, isNull);
    await t.ensureVisible(find.text(l.pairConfirm));
    await t.tap(find.text(l.pairConfirm));
    await t.pumpAndSettle();
    expect(target.toString(), 'wss://home.example:8443/connect/v1/pair');
    expect(find.text(l.pairConnecting), findsOneWidget);
    final digest = base64Url.encode(List.filled(32, 9)).replaceAll('=', '');
    claimed(digest);
    await t.pumpAndSettle();
    expect(find.text(l.pairWaiting), findsOneWidget);
    expect(find.text(l.loginWaitHint), findsOneWidget);
    expect(find.textContaining(RegExp(r'\b[0-9]{3} [0-9]{3}\b')), findsNothing);
    await t.tap(find.text(l.pairPhoneDetails));
    await t.pumpAndSettle();
    expect(find.textContaining(digest), findsOneWidget);
    await t.ensureVisible(find.text(l.commonCancel));
    _private(invite);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(cancellations, 1);
    claimed(digest);
    done.completeError(StateError(invite.toLink()));
    await t.pumpAndSettle();
    expect(find.text('saved.example'), findsOneWidget);
    expect(find.text(digest), findsNothing);
    expect(find.text(l.pairPhoneFailure), findsNothing);
    _private(invite);
  });

  testWidgets('disposing before claim aborts the operation', (t) async {
    final done = Completer<void>();
    var cancelled = false;
    final l = await _show(
      t,
      pair: (_, _, _) {
        return (
          done: done.future,
          cancel: () {
            cancelled = true;
          },
        );
      },
    );
    t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite(_example());
    await t.pumpAndSettle();
    await t.ensureVisible(find.text(l.pairConfirm));
    await t.tap(find.text(l.pairConfirm));
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    expect(cancelled, isTrue);
    done.complete();
    await t.pump();
  });

  testWidgets('paste only on demand; redact invalid input and failure, submit once', (t) async {
    final invite = _example(direct: null, relay: _trusted);
    expect(invite.canAutoRequest, isTrue);
    var reads = 0;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      return {'text': ++reads == 1 ? invite.secret : invite.toLink()};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final done = Completer<void>();
    final calls = <Uri>[];
    final l = await _show(
      t,
      pair: (_, endpoint, _) {
        calls.add(endpoint);
        return (done: done.future, cancel: () {});
      },
    );
    expect(reads, 0);
    await t.tap(find.text(l.pairPaste));
    await t.pumpAndSettle();
    expect(find.text(l.pairPhoneInvalid), findsOneWidget);
    _private(invite);
    await t.tap(find.text(l.pairPaste));
    await t.pumpAndSettle();
    expect(calls, isEmpty);
    _private(invite);
    final confirm = find.text(l.pairConfirm);
    await t.ensureVisible(confirm);
    await t.tap(confirm);
    await t.tap(confirm);
    await t.pump();
    expect(
      calls.single.toString(),
      '${Uri.parse(_trusted).replace(scheme: 'wss')}/v1/pair/${invite.serverId}/${invite.inviteId}/device',
    );
    done.completeError(StateError(invite.toLink()));
    await t.pumpAndSettle();
    expect(find.text(l.pairPhoneFailure), findsOneWidget);
    expect(calls, hasLength(1));
    expect(confirm, findsNothing);
    _private(invite);
  });
}
