import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/device/device_link.dart';
import 'package:unum_app/src/device/feature.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/mac_menu.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('net.tinyrack.unum/menu');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late DeviceLink link;
  late MacMenuFeature menu;
  late MacLoginFeature login;
  late String status;
  late List<MethodCall> calls;
  setUp(() {
    SharedPreferences.setMockInitialValues({'device.feature.launch_at_login': true});
    link = DeviceLink([]);
    menu = MacMenuFeature(link, ThisComputer());
    login = MacLoginFeature();
    link.features.addAll([menu, login]);
    calls = [];
    status = 'disabled';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'update' ? null : status;
    });
  });
  tearDown(() {
    menu.dispose();
    link.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });
  test('menu defaults on, login follows OS without registering, no remote tools', () async {
    await link.init();
    expect(link.enabled(menu), isTrue);
    expect(link.enabled(login), isFalse);
    expect(link.features.every((f) => f.tool == null), isTrue);
    expect(calls.any((c) => c.method == 'setLogin'), isFalse);
    Map labels() => calls.lastWhere((c) => c.method == 'update').arguments as Map;
    expect(labels()['open'], currentMessages.desktopOpenUnum);
    expect(labels()['computer'], contains(currentMessages.mcpOff));
    expect(labels()['server'], currentMessages.thisNotConnectedToTheServer);
    link.online = true;
    menu.refresh();
    expect(labels()['server'], currentMessages.thisConnectedToTheServer);
    await link.set(menu, false);
    expect(labels().containsKey('open'), isFalse);
    await link.init();
    expect(link.enabled(menu), isFalse);
    status = 'enabled';
    await link.refreshSystemSetting(login);
    expect(link.enabled(login), isTrue);
    expect(calls.any((c) => c.method == 'setLogin'), isFalse);
  });
  test('approval does not falsely enable login', () async {
    await link.init();
    status = 'approval';
    await expectLater(link.set(login, true), throwsA(isA<FeatureException>()));
    expect(link.enabled(login), isFalse);
    expect(calls.where((c) => c.method == 'setLogin').single.arguments, isTrue);
  });
  test('older systems still support the menu', () async {
    status = 'unsupported';
    await link.init();
    expect(link.supported(login), isFalse);
    expect(link.enabled(menu), isTrue);
  });
  test('overlapping quit requests share cleanup', () async {
    final device = DeviceFeatures.inert();
    final first = device.shutdown();
    expect(identical(first, device.shutdown()), isTrue);
    await first;
  });
}
