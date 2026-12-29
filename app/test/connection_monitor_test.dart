import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connection_monitor.dart';

void main() {
  testWidgets('slow handshake and late heartbeat do not force a reconnect', (tester) async {
    var attempts = 0, pings = 0;
    final monitor = ConnectionMonitor(reconnect: () => attempts++, ping: () => pings++, changed: () {});
    monitor.start();
    await tester.pump(const Duration(seconds: 12));
    expect(monitor.offline, isFalse);
    monitor.connected();
    await tester.pump(const Duration(seconds: 30));
    expect(pings, 1);
    expect(monitor.online, isTrue);
    monitor.received();
    await tester.pump(const Duration(seconds: 6));
    expect(monitor.online, isTrue);
    expect(attempts, 1);
    monitor.dispose();
  });

  testWidgets('a desktop device reconnects while hidden in the tray', (tester) async {
    var attempts = 0;
    final monitor = ConnectionMonitor(
      keepAliveWhenHidden: true,
      reconnect: () => attempts++,
      ping: () {},
      changed: () {},
    );
    monitor.start();
    monitor.connected();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    monitor.lost();
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, 2);
    monitor.dispose();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });
  testWidgets('a short outage does not flash offline; repeated failures do', (tester) async {
    var attempts = 0;
    final monitor = ConnectionMonitor(reconnect: () => attempts++, ping: () {}, changed: () {});
    monitor.start();
    monitor.connected();
    monitor.lost();
    monitor.lost();
    expect(monitor.online, isFalse);
    expect(monitor.offline, isFalse);
    await tester.pump(const Duration(milliseconds: 500));
    expect(attempts, 2);
    monitor.lost();
    await tester.pump(const Duration(milliseconds: 999));
    expect(attempts, 2);
    await tester.pump(const Duration(seconds: 4));
    expect(monitor.offline, isTrue);
    monitor.connected();
    expect(monitor.offline, isFalse);
    monitor.dispose();
  });
  testWidgets('heartbeat timeout and resume each initiate one recovery', (tester) async {
    var attempts = 0, pings = 0;
    final monitor = ConnectionMonitor(reconnect: () => attempts++, ping: () => pings++, changed: () {});
    monitor.start();
    monitor.connected();
    await tester.pump(const Duration(seconds: 20));
    expect(pings, 1);
    monitor.received();
    await tester.pump(const Duration(seconds: 36));
    expect(attempts, 2);
    monitor.connected();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    monitor.lost();
    await tester.pump(const Duration(minutes: 1));
    expect(monitor.offline, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(attempts, 3);
    monitor.dispose();
  });
  testWidgets('hidden macOS device link continues heartbeat and retry without duplicating on resume', (
    tester,
  ) async {
    var attempts = 0, pings = 0;
    final monitor = ConnectionMonitor(
      keepAliveWhenHidden: true,
      reconnect: () => attempts++,
      ping: () => pings++,
      changed: () {},
    );
    monitor.start();
    monitor.connected();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 20));
    expect(pings, 1);
    await tester.pump(const Duration(seconds: 16));
    expect(attempts, 2);
    monitor.connected();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(attempts, 2);
    monitor.dispose();
  });
}
