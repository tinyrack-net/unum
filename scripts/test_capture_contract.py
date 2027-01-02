"""Run with python3 scripts/test_capture_contract.py; no browser or Pillow."""

import asyncio
import contextlib
import io
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

if __package__:
    from .ui import capture
else:
    from ui import capture


class CaptureContract(unittest.TestCase):
    def test_flutter_launcher(self):
        for platform, name in [('win32', 'flutter.bat'), ('darwin', 'flutter'), ('linux', 'flutter')]:
            sdk = Path('Flutter SDK 한글') / name
            with (self.subTest(platform=platform), patch.object(sys, 'platform', platform),
                  patch.object(capture.shutil, 'which', return_value=str(sdk)) as which):
                self.assertEqual(capture.flutter(), str(sdk.absolute()))
                which.assert_called_once_with(name)

    def test_options(self):
        for flags in (['--check-pixels'], ['--clock-ms', '1.5'],
                      ['--watch', '--widget'], ['--watch', '--rebuild']):
            self.reject(flags)
        for mode in ('--widget', '--watch'):
            self.reject([mode, '--clock-ms', '0'])
            self.reject([mode, '--before', '.', '--check-pixels'])
            self.assertFalse(capture.parse_args(['chat', mode, '--before', '.']).check_pixels)

    def test_surface_options(self):
        self.assertEqual(capture.parse_args(['--surfaces-only', '--rebuild']).scenes, [])
        args = capture.parse_args(['--surfaces', 'chat.new', '--theme', 'dark'])
        self.assertEqual((args.scenes, args.theme), (['chat.new'], ['dark']))
        for flags in ([], ['--surfaces'], ['--surfaces-only', 'chat'],
                      ['--surfaces-only', '--surfaces'], ['--surfaces-only', '--before', '.'],
                      ['--surfaces-only', '--device', 'desktop'], ['--surfaces-only', '--clock-ms', '0']):
            self.reject(flags, scenes=())
        for mode in ('--watch', '--widget'):
            self.reject(['--surfaces', mode])
            self.reject(['--surfaces-only', mode], scenes=())

    def reject(self, flags, scenes=('chat',)):
        with self.subTest(flags=flags), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as error:
                capture.parse_args([*scenes, *flags])
            self.assertEqual(error.exception.code, 2)

    def test_baseline(self):
        spec = dict(scene='chat', width=390, height=844, theme='dark', file='a.png')
        with tempfile.TemporaryDirectory() as tmp:
            before = Path(tmp)
            (before / 'a.png').touch()

            def check(screen, clock=None, **metadata):
                (before / 'manifest.json').write_text(json.dumps(
                    dict(screens=[screen], cache='hit', **metadata)), encoding='utf-8')
                capture.validate_baseline(before, [spec], clock)

            check(spec)  # Legacy profile manifest, no fixed clock.
            check(spec, 0, mode='web', clock_ms=0)
            check(spec, 1700000000000, mode="web", clock_ms=1700000000000, clock_unit="ms")
            with self.assertRaisesRegex(SystemExit, "Legacy fixed-clock"):
                check(spec, 1700000000000, mode="web", clock_ms=1700000000000)
            for mode in ('watch', 'widget'):
                with self.assertRaisesRegex(SystemExit, 'mode'):
                    check(spec, mode=mode)
            for old, new in ((None, 0), (0, None), (1, 2)):
                with self.assertRaisesRegex(SystemExit, 'clock'):
                    check(spec, new, clock_ms=old)
            for key in spec:
                with self.subTest(key=key), self.assertRaisesRegex(SystemExit, 'screen'):
                    check({**spec, key: 'different'})

    def test_tablet_touch_is_independent_of_width(self):
        self.assertIn('tablet', capture.parse_args(['chat']).device)
        for touch in (True, False):
            browser = AsyncMock()
            browser.new_page.return_value.on = Mock()
            width, height = capture.CAPTURE_DEVICES['tablet']
            spec = dict(scene='chat', width=width, height=height, theme='dark', file='a.png', touch=touch)
            asyncio.run(capture.render(browser, 'http://localhost', spec))
            self.assertEqual(browser.new_page.await_args.kwargs['has_touch'], touch)

    def test_fixed_before_navigation(self):
        browser = AsyncMock()
        page = browser.new_page.return_value
        page.on = Mock()
        spec = dict(scene='chat', width=390, height=844, theme='dark', file='a.png')
        asyncio.run(capture.render(browser, 'http://localhost', spec, 1782900000250))
        page.clock.set_fixed_time.assert_awaited_once_with(1782900000.25)
        names = [call[0] for call in page.mock_calls]
        self.assertLess(names.index('clock.set_fixed_time'), names.index('goto'))

    def test_all_artifacts_before_failure(self):
        for strict, changed in ((False, True), (True, False), (True, True)):
            with self.subTest(strict=strict, changed=changed), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp)
                args = capture.parse_args(['chat', '--before', 'old', '--clock-ms', '0'])
                args.check_pixels = strict
                specs = [dict(file=str(out / name), width=2, height=1)
                         for name in ('a.png', 'b.png')]
                pil = Mock()
                img = pil.Image.open.return_value.convert.return_value
                img.size = (2, 1)
                img.getcolors.return_value = None
                bounds = [0, 0, 1, 1] if changed else None
                pil.ImageChops.difference.return_value.getbbox.side_effect = [bounds, None]
                failure = (self.assertRaisesRegex(SystemExit, 'a.png')
                           if strict and changed else contextlib.nullcontext())
                with (patch.dict(sys.modules, {'PIL': pil}),
                      patch.object(capture, 'sheet') as sheet,
                      contextlib.redirect_stdout(io.StringIO()), failure):
                    capture.write_results(args, specs, out, 'miss', time.monotonic())
                self.assertEqual([c.args[1].name for c in sheet.call_args_list],
                                 ['compare-a.png', 'compare-b.png', 'overview.png'])
                self.assertEqual(pil.Image.open.return_value.convert.call_count, 4)
                pil.Image.open.return_value.convert.assert_called_with('RGB')
                manifest = json.loads((out / 'manifest.json').read_text(encoding='utf-8'))
                self.assertEqual(manifest['mode'], 'web')
                self.assertEqual(manifest['clock_ms'], 0)
                self.assertEqual([s['changed_bounds'] for s in manifest['screens']],
                                 [bounds, None])


class CaptureWeb(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(contextlib.chdir(tmp))
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(patch.dict(capture.os.environ))
        app = Path('app').resolve()
        (app / 'web').mkdir(parents=True)
        (app / 'web/index.html').write_text('<script src="capsule_host.js"></script>')
        self.web = app / 'build/capture'
        self.web.parent.mkdir(parents=True)
        self.enterContext(patch.multiple(capture, APP=app, WEB=self.web))
        self.launcher = str(app.parent / 'Flutter SDK 한글/flutter.bat')
        self.enterContext(patch.object(capture, 'flutter', return_value=self.launcher))
        self.version = self.enterContext(patch.object(capture.sp, 'check_output', return_value=b'flutter'))
        self.run_command = self.enterContext(patch.object(capture.sp, 'run', side_effect=self.flutter))

    def flutter(self, cmd, *, cwd, check):
        self.assertEqual(cmd[:3], [self.launcher, 'build', 'web'])
        self.assertTrue(check)
        self.assertEqual(cwd, capture.APP)
        folder = cwd / Path(cmd[cmd.index('-o') + 1])
        (folder / 'assets').mkdir(parents=True, exist_ok=True)
        (folder / 'index.html').write_bytes((cwd / 'web/index.html').read_bytes())
        for name in ('main.dart.js', 'flutter_bootstrap.js', 'capsule_host.js',
                     'assets/FontManifest.json', 'assets/extra'):
            (folder / name).write_text('built', encoding='utf-8')

    def main(self, *args):
        with patch.object(sys, 'argv', ['capture', *args]):
            capture.main()

    def test_widget_launcher(self):
        self.run_command.side_effect = None
        with patch.object(capture, 'write_results'):
            self.main('chat', '--widget')
        cmd, = self.run_command.call_args.args
        self.assertEqual(cmd, [self.launcher, 'test', 'test/capture_widget.dart'])
        options = self.run_command.call_args.kwargs
        self.assertEqual(options['cwd'], capture.APP)
        specs = json.loads(options['env']['CAPTURE_SPECS'])
        self.assertEqual(len(specs), 6)
        self.assertEqual({(s['width'], s['touch']) for s in specs},
                         {(390, True), (820, True), (1280, False)})

    def test_windows_watch(self):
        url = 'http://127.0.0.1:1234'
        with (patch.object(sys, 'platform', 'win32'), patch.object(capture.sp, 'Popen') as popen,
              patch.object(capture, 'capture') as shoot, patch('builtins.input', return_value='q')):
            proc = popen.return_value.__enter__.return_value
            proc.stdout = [json.dumps([{'event': event, 'params': params}]) for event, params in (
                ('app.start', {'appId': 'demo'}), ('app.webLaunchUrl', {'url': url}),
                ('app.started', {}))]
            self.main('chat', '--watch')
            self.assertEqual(popen.call_args.args[0][:3], [self.launcher, 'run', '--machine'])
            self.assertEqual(popen.call_args.kwargs['encoding'], 'utf-8')
            self.assertEqual(shoot.call_args.args[1], url)
            proc.stdin.close.assert_called_once()
            proc.terminate.assert_not_called()

    def test_cache_integrity(self):
        self.assertEqual(capture.build(False), 'miss')
        self.assertEqual(capture.build(False), 'hit')
        (self.web / 'assets/extra').write_text('other', encoding='utf-8')
        self.assertEqual(capture.build(False), 'miss')
        (self.web / 'main.dart.js').unlink()
        self.assertEqual(capture.build(False), 'miss')
        self.assertEqual(capture.build(True), 'miss')
        self.assertEqual(self.run_command.call_count, 4)
        # Changing output paths defeats Flutter's incremental compilation.
        self.assertEqual({c.args[0][-1] for c in self.run_command.call_args_list},
                         {str((self.web.parent / 'capture-profile-v2').resolve())})

        self.version.assert_called_with([self.launcher, '--version', '--machine'])
        self.assertNotIn(b'\r', (self.web / '.inputs').read_bytes())

    def test_changed_inputs_never_stamp_stale_build(self):
        def changed(*args, **kwargs):
            self.flutter(*args, **kwargs)
            (capture.APP / 'pubspec.yaml').write_text('changed', encoding='utf-8')

        self.run_command.side_effect = changed
        with self.assertRaisesRegex(RuntimeError, 'sources changed'):
            capture.build(False)
        self.assertFalse((self.web / '.inputs').exists())
        self.assertEqual(capture.build(False), 'miss')
        self.assertEqual(capture.build(False), 'hit')

    def test_override_bypasses_cache(self):
        capture.build(False)
        (capture.APP / 'pubspec_overrides.yaml').write_text('dependency_overrides: {}', encoding='utf-8')
        self.assertEqual(capture.build(False), 'miss')
        self.assertEqual(capture.build(False), 'miss')
        self.assertFalse((self.web / '.inputs').exists())

    def test_failed_rebuild_preserves_cache_and_skips_gate(self):
        capture.build(False)
        self.run_command.side_effect = capture.sp.CalledProcessError(3, 'flutter')
        with self.assertRaises(capture.sp.CalledProcessError):
            self.main('--surfaces-only', '--rebuild')
        self.assertEqual(self.run_command.call_count, 2)
        self.assertEqual(capture.build(False), 'hit')

    def test_surface_modes_share_one_locked_build(self):
        events = []

        file_lock = capture.verify_lock.file_lock

        @contextlib.contextmanager
        def tracked_lock(path):
            self.assertEqual(path, self.web.parent / 'capture.lock')
            with file_lock(path) as wait:
                events.append('lock')
                yield wait
            events.append('unlock')

        self.enterContext(patch.object(capture.verify_lock, 'file_lock', tracked_lock))

        def command(cmd, *, check, **kwargs):
            if cmd[0] == self.launcher:
                events.append('build')
                return self.flutter(cmd, check=check, **kwargs)
            if cmd[3] == 'scripts/ui/header_gate.py':
                self.assertEqual(cmd[4:], ['app/build/capture', 'out/surfaces/headers'])
                self.assertTrue(check)
                events.append('headers')
                return
            self.assertEqual(cmd, ['uv', 'run', '-q', 'scripts/ui/surface_gate.py',
                                   'app/build/capture', 'out/surfaces', '--parallel'])
            self.assertTrue(check)
            events.append('gate')

        self.run_command.side_effect = command
        self.main('--surfaces-only')
        self.assertFalse(Path('out/captures').exists())
        with (patch.object(capture, 'ThreadingHTTPServer'), patch.object(capture, 'threading'),
              patch.object(capture, 'shoot', new_callable=AsyncMock) as shoot,
              patch.object(capture, 'write_results', side_effect=lambda *a: events.append(a[3]))):
            self.main('chat', '--surfaces')
            self.main('chat', '--surfaces', '--rebuild')
            self.main('chat')
            self.assertEqual(shoot.await_count, 3)
        self.assertEqual(events, ['lock', 'build', 'gate', 'headers', 'unlock',
                                  'lock', 'hit', 'gate', 'headers', 'unlock',
                                  'lock', 'build', 'miss', 'gate', 'headers', 'unlock',
                                  'lock', 'hit', 'unlock'])

    def test_gate_failure_preserves_evidence(self):
        capture.build(False)
        output = Path('out/surfaces')
        output.mkdir(parents=True)
        (output / 'original.png').write_text('ok', encoding='utf-8')

        def fail(cmd, *, check):
            output.mkdir()
            (output / 'failure.png').write_text('failed', encoding='utf-8')
            raise capture.sp.CalledProcessError(7, cmd)

        self.run_command.side_effect = fail
        with self.assertRaises(capture.sp.CalledProcessError) as error:
            self.main('--surfaces-only')
        self.assertEqual(error.exception.returncode, 7)
        self.assertEqual((output / 'original.png').read_text(encoding='utf-8'), 'ok')
        failed, = Path('out').glob('surfaces-failed-*/failure.png')
        self.assertEqual(failed.read_text(encoding='utf-8'), 'failed')


if __name__ == '__main__':
    unittest.main()
