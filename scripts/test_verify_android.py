"""Host-only tests. Never invoke SDK tools, including adb discovery."""

import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import android_native as android


SERIAL = 'emulator-5580'
DEVICES = (b'List of devices attached\nphone device transport_id:1\n'
           b'emulator-5554 offline transport_id:3\nemulator-5580 device model:sdk transport_id:4\n')
PNG = b'\x89PNG\r\n\x1a\nimageIEND\xaeB`\x82'


class Android(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.out = self.root / 'out'
        self.env = {'BASE': 'http://127.0.0.1:18033', 'OUT': str(self.out)}
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.run_mock = self.enterContext(patch.object(subprocess, 'run', side_effect=AssertionError))
        self.enterContext(patch.object(subprocess, 'Popen', side_effect=AssertionError))

    def test_loopback_and_fresh_outputs_only(self):
        for base in ('https://127.0.0.1:123', 'http://127.0.0.1:65536', 'http://127.0.0.1:0',
                     'http://127.0.0.1:100@host', 'http://localhost:3000', self.env['BASE'] + '?x=1'):
            with self.assertRaises(ValueError):
                android.inputs(dict(self.env, BASE=base))
        with self.assertRaises(ValueError):
            android.inputs(dict(self.env, OUT='app'))
        self.assertEqual(android.inputs(self.env), ('18033', self.out))
        (self.out / 'capsule-android.png').touch()
        with self.assertRaises(ValueError):
            android.inputs(self.env)

    def test_native_sdks(self):
        with patch.object(Path, 'home', return_value=self.root):
            for host, directory, binary in [('win32', 'Android/Sdk', 'adb.exe'),
                                            ('darwin', 'Library/Android/sdk', 'adb'),
                                            ('linux', 'Android/Sdk', 'adb')]:
                adb = self.root / directory / 'platform-tools' / binary
                adb.parent.mkdir(parents=True, exist_ok=True)
                adb.touch()
                self.assertEqual(android.sdk_adb({'LOCALAPPDATA': str(self.root)}, host), adb)
                self.assertEqual(android.sdk_adb({'ANDROID_HOME': str(adb.parents[1])}, host), adb)
            with self.assertRaises(RuntimeError):
                android.sdk_adb({'ANDROID_HOME': str(self.out)}, 'linux')

    def test_platform_build_is_private_and_not_stale(self):
        self.enterContext(contextlib.chdir(self.root))
        props = Path('app/android/gradle.properties')
        props.parent.mkdir(parents=True)
        props.write_text('original')
        app = self.root / 'snapshot/app'
        self.run_mock.side_effect = None
        with patch.object(subprocess, 'check_output', return_value=b'app/android/gradle.properties\0'), \
                patch.object(android, 'native', side_effect=lambda cmd: (cmd, {})):
            with self.assertRaisesRegex(RuntimeError, 'APK'):
                android.build(app, '18033', 'android-arm64', {})
        self.assertEqual(props.read_text(), 'original')
        snapshot = (app / 'android/gradle.properties').read_text()
        self.assertIn('android.builder.sdkDownload=false', snapshot)
        self.assertIn('org.gradle.daemon=false', snapshot)
        self.assertIn('kotlin.compiler.execution.strategy=in-process', snapshot)
        self.assertEqual(self.run_mock.call_args.kwargs['cwd'], app)
        self.assertEqual(self.run_mock.call_args.args[0], [
            'flutter', 'build', 'apk', '--no-pub', '--flavor', 'play', '--debug', '--target-platform',
            'android-arm64', '-t', 'integration_test/android_test.dart',
            '--dart-define=UNUM_TEST_BASE=http://10.0.2.2:18033'])

    def emulator(self, *outputs):
        self.run_mock.side_effect = [Mock(stdout=result) for result in outputs]
        return android.Emulator('adb', {})

    def test_no_physical_offline_wrong_or_ambiguous_fallback(self):
        for outputs in [(DEVICES.split(b'emulator-5580')[0],), (DEVICES, b'other\nOK\n'),
                        (DEVICES + b'emulator-5590 device transport_id:5\n', b'unum_test\nOK', b'unum_test\nOK')]:
            with self.assertRaisesRegex(RuntimeError, 'exactly one'):
                self.emulator(*outputs)
        for call in self.run_mock.call_args_list:
            args = call.args[0][1:]
            if args != ['devices', '-l']:
                self.assertIn(args[1], (SERIAL, 'emulator-5590'))
                self.assertEqual(args[2:], ['emu', 'avd', 'name'])

    def test_windows_console_line_endings_still_require_exact_identity(self):
        self.assertEqual(self.emulator(DEVICES, b'unum_test\r\r\nOK\r\r\n').serial, SERIAL)
        for reply in [b'other\r\r\nOK\r\r\n', b'unum_test\r\r\nextra\r\r\nOK\r\r\n']:
            with self.assertRaisesRegex(RuntimeError, 'exactly one'):
                self.emulator(DEVICES, reply)

    def test_revalidate_before_every_operation_including_cleanup(self):
        ok = b'unum_test\r\nOK\r\n'
        device = self.emulator(DEVICES, ok, ok, SERIAL.encode(), b'1', ok, SERIAL.encode(), b'OK', b'other\nOK')
        self.assertEqual(device.shell('getprop', 'ro.kernel.qemu'), '1')
        device.run('emu', 'geo', 'fix', '126.978', '37.5665')
        with self.assertRaisesRegex(RuntimeError, 'Lost dedicated'):
            device.shell('am', 'force-stop', '--user', '0', android.PACKAGE)
        calls = [c.args[0] for c in self.run_mock.call_args_list]
        self.assertIn(['adb', '-t', '4', 'shell', 'getprop', 'ro.kernel.qemu'], calls)
        self.assertIn(['adb', '-s', SERIAL, 'emu', 'geo', 'fix', '126.978', '37.5665'], calls)
        self.assertFalse(any('force-stop' in cmd for cmd in calls))
        device = self.emulator(DEVICES, ok, ok, b'phone')
        with self.assertRaisesRegex(RuntimeError, 'transport changed'):
            device.run('install', '-r', '--user', '0', 'test.apk')

    def test_read_only_settings_and_manual_permissions(self):
        device = object.__new__(android.Emulator)
        for values in [('0',), ('1', '1', '10'), ('1', '1', '0', 'false'), ('1', '1', '0', 'true', '1')]:
            device.shell = Mock(side_effect=values)
            with self.assertRaises(RuntimeError):
                device.ready()
            for call in device.shell.call_args_list:
                self.assertNotIn('put', call.args)
                self.assertNotIn('set-location-enabled', call.args)
        device.shell = Mock(side_effect=['1', '1', '0', 'true', '0', 'x86_64'])
        self.assertEqual(device.ready(), 'android-x64')
        coarse = '    User 0: installed=true\n      android.permission.ACCESS_COARSE_LOCATION: granted=true\n'
        fine = '      android.permission.ACCESS_FINE_LOCATION: granted=true, flags=[]'
        device.shell = Mock(side_effect=[coarse + '    User 10:\n' + fine, coarse + fine])
        with self.assertRaisesRegex(RuntimeError, 'precise'):
            device.permissions()
        device.permissions()

    def test_unset_handwriting_requires_visible_gboard_off(self):
        package = 'com.google.android.inputmethod.latin'
        xml = (f'<hierarchy><node class="android.widget.LinearLayout">'
               f'<node text="Use stylus to write in text fields" package="{package}" enabled="true"/>'
               f'<node class="android.widget.Switch" package="{package}" enabled="true" '
               'checkable="true" checked="false"/></node></hierarchy>')
        for page in [xml, '', '<broken></hierarchy>', xml.replace('false', 'true'),
                     xml.replace(package, 'other'), xml.replace('Use stylus', 'Other'),
                     xml.replace('</hierarchy>', '<node checkable="true"/></hierarchy>')]:
            device = object.__new__(android.Emulator)
            device.shell = Mock(side_effect=['1', '1', '0', 'true', 'null', package + '/ime', 'x86_64'])
            device.run = Mock(return_value=page.encode())
            if page == xml:
                self.assertEqual(device.ready(), 'android-x64')
            else:
                with self.assertRaisesRegex(RuntimeError, 'stylus'):
                    device.ready()
            device.run.assert_called_once_with('exec-out', 'uiautomator', 'dump', '/dev/tty')

    def test_no_auto_grant_or_launch_without_permission(self):
        device = Mock()
        device.run.return_value = b'Success\r\n'
        device.permissions.side_effect = RuntimeError('manual')
        with self.assertRaisesRegex(RuntimeError, 'manual'):
            android.exercise(device, 'test.apk', self.out)
        device.run.assert_called_once_with('install', '-r', '--user', '0', 'test.apk', timeout=120)
        device.shell.assert_not_called()

    def test_timeout_never_relaunches_or_accepts_foreign_focus(self):
        for focused in [False, True]:
            device = Mock()
            device.run.return_value = b'Success\n'
            device.shell.side_effect = ['', '', 'Status: timeout', '42', '']
            with patch.object(android, 'focus', return_value=focused), patch.object(android, 'observe') as observe, \
                    patch.object(android.time, 'monotonic', side_effect=[0, 16]):
                if focused:
                    android.exercise(device, 'test.apk', self.out)
                    observe.assert_called_once()
                    self.assertEqual(observe.call_args.args[-1], '42')
                else:
                    with self.assertRaisesRegex(RuntimeError, 'focus'):
                        android.exercise(device, 'test.apk', self.out)
                    observe.assert_not_called()
            self.assertEqual(sum(call.args[:2] == ('am', 'start') for call in device.shell.call_args_list), 1)

    def test_cold_focus_wait_is_bound_to_original_pid(self):
        for resumed in ['42', '99']:
            device = Mock()
            device.run.return_value = b'Success\n'
            device.shell.side_effect = ['', '', 'Status: timeout', '42', resumed, '']
            with patch.object(android, 'focus', side_effect=[False, True]), patch.object(android, 'observe') as observe, \
                    patch.object(android.time, 'sleep'):
                if resumed == '42':
                    android.exercise(device, 'test.apk', self.out)
                    observe.assert_called_once()
                else:
                    with self.assertRaisesRegex(RuntimeError, 'process changed'):
                        android.exercise(device, 'test.apk', self.out)
                    observe.assert_not_called()
            self.assertEqual(sum(c.args[:2] == ('am', 'start') for c in device.shell.call_args_list), 1)

    def test_ownership_lock_and_target(self):
        self.enterContext(patch.dict(os.environ, dict(self.env, ANDROID_SERIAL='phone', ADB_SERVER_SOCKET='tcp:remote')))
        self.enterContext(patch.object(android, 'sdk_adb', return_value=self.root / 'platform-tools/adb'))
        lock = self.enterContext(patch.object(android, 'file_lock'))
        emulator = self.enterContext(patch.object(android, 'Emulator'))
        device = emulator.return_value
        device.serial = SERIAL
        device.run.return_value = b'Success\n'
        device.shell.side_effect = ['', '', 'Status: ok', '42', '']
        build = self.enterContext(patch.object(android, 'build', return_value='app.apk'))
        observe = self.enterContext(patch.object(android, 'observe', side_effect=RuntimeError('test failed')))
        with self.assertRaisesRegex(RuntimeError, 'test failed'):
            android.main()
        self.assertFalse(lock.call_args.args[0].is_relative_to(self.out))
        lock.return_value.__exit__.assert_called_once()
        self.assertNotIn('ADB_SERVER_SOCKET', emulator.call_args.args[1])
        self.assertEqual(build.call_args.args[3]['ANDROID_SERIAL'], SERIAL)
        self.assertEqual(observe.call_args.args[-1], '42')
        self.assertEqual(device.shell.call_args_list[2].kwargs, {'timeout': 45})
        self.assertIn(('am', 'start', '-W', '--user', '0', '-n', 'net.tinyrack.unum/.MainActivity'),
                      [c.args for c in device.shell.call_args_list])
        self.assertEqual(device.shell.call_args.args, ('am', 'force-stop', '--user', '0', android.PACKAGE))

    def test_foreign_focus_prompt_or_truncated_image_never_saved(self):
        device = Mock()
        path = self.root / 'shot.png'
        for window in ('mCurrentFocus= com.android.permissioncontroller/', 'mCurrentFocus= net.tinyrack.unum.other/',
                       'mCurrentFocus= net.tinyrack.unum/'):
            device.shell.return_value = window
            device.run.return_value = PNG[:-1]
            with self.assertRaises(RuntimeError):
                android.capture(device, path)
        self.assertFalse(path.exists())
        device.shell.assert_called_with('dumpsys', 'window', 'displays')
        self.assertEqual(device.run.call_count, 1)
        device.run.assert_called_with('exec-out', 'screencap', '-p')

    def test_evidence_and_current_run_only(self):
        self.out.mkdir()
        device = Mock()
        device.shell.return_value = 'mCurrentFocus=Window{42 u0 net.tinyrack.unum/.MainActivity}'
        log = ('I/flutter (   42): All tests passed!\nI/UnumRun ( 321): abc\n'
               'I/flutter (  100): All tests passed!\n')
        outputs = []
        self.assertEqual(len(android.SHOTS), 21)
        for text in android.SHOTS.values():
            log += f'I/flutter (   42): {text}\n'
            outputs.extend([b'OK', log.encode(), PNG])
        log += 'I/flutter (   42): ok   resource sync: done\nI/flutter (   42): All tests passed!\n'
        device.run.side_effect = outputs + [b'OK', log.encode()]
        with patch.object(android.time, 'sleep'):
            android.observe(device, self.out, 'abc', '42')
        self.assertEqual({p.stem for p in self.out.glob('*.png')}, set(android.SHOTS))
        self.assertEqual(device.run.call_args_list[0].args, ('emu', 'geo', 'fix', '126.978', '37.5665'))

    def test_location_phase_may_finish_after_screenshot_budget(self):
        device = Mock()
        device.shell.return_value = 'mCurrentFocus=Window{42 u0 net.tinyrack.unum/.MainActivity}'
        marker = b'I/UnumRun (321): abc\nI/flutter (42): android pills: passed\n'
        done = marker + b'I/flutter (42): ok resource sync: done\nI/flutter (42): All tests passed!\n'
        device.run.side_effect = [b'OK', marker, b'OK', done]
        with patch.object(android, 'SHOTS', {}), patch.object(android.time, 'sleep'), \
                patch.object(android.time, 'monotonic', side_effect=[0, 119, 119, 119, 119, 130, 130, 131]):
            android.observe(device, self.out, 'abc', '42')

    def test_failure_or_missing_boundary_or_evidence(self):
        passed = b'I/flutter (42): All tests passed!\n'
        marker = b'I/UnumRun (123): abc\n'
        for log, reason in [(passed, 'boundary'), (marker + passed, 'Incomplete'),
                            (marker + passed + b'I/flutter (42): Some tests failed', 'failed')]:
            device = Mock()
            device.run.side_effect = [b'OK', log]
            with self.assertRaisesRegex(RuntimeError, reason):
                android.observe(device, self.out, 'abc', '42')
