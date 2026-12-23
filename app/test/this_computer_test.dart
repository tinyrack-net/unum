import 'dart:convert';

import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/local_scope.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = CoreConfig(baseUrl: 'https://first.test/', token: 'first');
  const second = CoreConfig(baseUrl: 'https://second.test', token: 'second');

  test('folder consent never starts unrestricted envd and pairing stays on its server', () async {
    SharedPreferences.setMockInitialValues({
      'device.feature.this_computer': true,
      'device.this_computer': jsonEncode({
        'env': 'old-pc',
        'token': 'old-pairing',
        'read_write': true,
        'roots': ['/one'],
      }),
    });
    final c = ThisComputer();
    await c.init();
    c.signedIn(first);
    expect(c.name, isNull);
    expect(c.enabled, isFalse);
    expect(c.state, EnvdState.off);
    final prefs = await SharedPreferences.getInstance();
    final key = 'device.this_computer.v2.${localScope(first)}';
    expect(prefs.containsKey(key), isFalse);
    await c.setEnabled(false);
    expect(jsonDecode(prefs.getString(key)!)['enabled'], isFalse);
    await c.signedOut();
    c.signedIn(second);
    expect(c.name, isNull);
    expect(c.enabled, isFalse);
    expect(prefs.containsKey('device.this_computer.v2.${localScope(second)}'), isFalse);
    await c.signedOut();
    c.signedIn(first.withToken('next-login'));
    expect(c.name, isNull);
    expect(c.enabled, isFalse);
    expect(c.needsConsent, isFalse);
  });

  test('pairings and opt-in never cross accounts, servers or hosting mode', () async {
    const local = CoreConfig(baseUrl: 'https://first.test', local: true, token: 'first');
    final legacy = jsonEncode({'enabled': true, 'env': 'old'});
    SharedPreferences.setMockInitialValues({
      'device.this_computer.local': legacy,
      'device.this_computer.full.https://first.test': legacy,
      'device.this_computer.v2.${localScope(first, accountId: 'a')}': jsonEncode({
        'enabled': true,
        'env': 'a-pc',
      }),
    });
    final computer = ThisComputer();
    await computer.init();
    computer.signedIn(first, accountId: 'a');
    expect(computer.enabled, isTrue);
    expect(computer.name, 'a-pc');
    computer.signedIn(first.withToken('new'), accountId: 'b');
    expect(computer.enabled, isFalse);
    expect(computer.name, isNull);
    await computer.setEnabled(false);
    computer.signedIn(local, accountId: 'a');
    expect(computer.enabled, isFalse);
    expect(computer.name, isNull);
    computer.signedIn(second, accountId: 'a');
    expect(computer.enabled, isFalse);
    computer.signedIn(first.withToken('another'), accountId: 'a');
    expect(computer.enabled, isTrue);
    await computer.signedOut();
  });

  test('missing identity isolates logins and never uses raw token keys', () {
    final config = first.withToken('session-placeholder');
    expect(localScope(config), isNot(contains(config.token!)));
    expect(localScope(config), isNot(localScope(first)));
    expect(localScope(config, accountId: ''), localScope(config));
    expect(localScope(config, accountId: config.token), isNot(localScope(config)));
    expect(() => localScope(first.withToken(null)), throwsStateError);
  });

  test('computer names are valid, bounded and do not replace another environment', () {
    expect(ThisComputer.environmentName('My PC!', {'my-pc', 'my-pc-2'}), 'my-pc-3');
    expect(ThisComputer.environmentName('컴퓨터', {}), 'computer');
    expect(ThisComputer.environmentName('A' * 70, {'a' * 40}), '${'a' * 38}-2');
  });
}
