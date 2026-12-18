import 'dart:convert';

import 'package:agent_app/src/core_client.dart';
import 'package:agent_app/src/device/this_computer.dart';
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
    await c.init(first);
    c.signedIn(first);
    expect(c.name, 'old-pc');
    expect(c.enabled, isFalse);
    expect(c.state, EnvdState.off);
    final prefs = await SharedPreferences.getInstance();
    const key = 'device.this_computer.full.https://first.test';
    expect(jsonDecode(prefs.getString(key)!)['enabled'], isNull);
    await c.setEnabled(false);
    expect(jsonDecode(prefs.getString(key)!)['enabled'], isFalse);
    await c.signedOut();
    c.signedIn(second);
    expect(c.name, isNull);
    expect(c.enabled, isFalse);
    expect(prefs.containsKey('device.this_computer.full.https://second.test'), isFalse);
    await c.signedOut();
    c.signedIn(first.withToken('next-login'));
    expect(c.name, 'old-pc');
    expect(c.enabled, isFalse);
    expect(c.needsConsent, isFalse);
  });

  test('computer names are valid, bounded and do not replace another environment', () {
    expect(ThisComputer.environmentName('My PC!', {'my-pc', 'my-pc-2'}), 'my-pc-3');
    expect(ThisComputer.environmentName('컴퓨터', {}), 'computer');
    expect(ThisComputer.environmentName('A' * 70, {'a' * 40}), '${'a' * 38}-2');
  });
}
