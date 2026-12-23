import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/local_scope.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/device/wsl_discovery.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = '{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}';
  test('WSL discovery accepts registered GUIDs and excludes appliance distributions', () {
    final found = WslDistribution.parse(
      jsonEncode([
        for (final name in ['docker-desktop', 'rancher-desktop-data', '개발 Ubuntu'])
          {'name': name, 'id': id.toUpperCase(), 'version': 2},
        {'name': 'bad', 'id': 'bad'},
      ]),
    );
    expect(found.single.id, id);
    expect(found.single.name, '개발 Ubuntu');
    expect(found.single.version, 2);
    expect(WslDistribution.parse('[]'), isEmpty);
  });
  test('new distributions default on and opt-outs are scoped to server and registration', () async {
    const first = CoreConfig(baseUrl: 'https://first.test', token: 'one');
    SharedPreferences.setMockInitialValues({
      'device.this_computer.v2.${localScope(first, accountId: 'a')}.wsl.$id': jsonEncode({'enabled': false}),
    });
    final computer = ThisComputer();
    await computer.init();
    computer.signedIn(first, accountId: 'a');
    expect(computer.wslEnabled(id), isFalse);
    expect(computer.wslEnabled('new'), isTrue);
    computer.signedIn(first.withToken('other'), accountId: 'b');
    expect(computer.wslEnabled(id), isTrue);
    await computer.signedOut();
    computer.signedIn(
      const CoreConfig(baseUrl: 'https://second.test', token: 'two'),
      accountId: 'a',
    );
    expect(computer.wslEnabled(id), isTrue);
    await computer.signedOut();
  });
  test('WSL environment metadata round trips without a guest probe', () {
    const origin = WslOrigin('dev-pc', 'Ubuntu', 2);
    final env = EnvInfo.fromJson({
      'name': 'dev-pc-wsl-ubuntu',
      'provider': 'node',
      'state': 'connected',
      'os': 'linux',
      'wsl': origin.toJson(),
    });
    expect(env.wsl?.parentEnv, 'dev-pc');
    expect(env.home, isNull);
    expect(env.wsl?.distribution, 'Ubuntu');
  });
}
