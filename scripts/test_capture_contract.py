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
    def test_options(self):
        for flags in (['--check-pixels'], ['--clock-ms', '1.5'],
                      ['--watch', '--widget'], ['--watch', '--rebuild']):
            self.reject(flags)
        for mode in ('--widget', '--watch'):
            self.reject([mode, '--clock-ms', '0'])
            self.reject([mode, '--before', '.', '--check-pixels'])
            self.assertFalse(capture.parse_args(['chat', mode, '--before', '.']).check_pixels)

    def reject(self, flags):
        with self.subTest(flags=flags), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as error:
                capture.parse_args(['chat', *flags])
            self.assertEqual(error.exception.code, 2)

    def test_baseline(self):
        spec = dict(scene='chat', width=390, height=844, theme='dark', file='a.png')
        with tempfile.TemporaryDirectory() as tmp:
            before = Path(tmp)
            (before / 'a.png').touch()

            def check(screen, clock=None, **metadata):
                (before / 'manifest.json').write_text(json.dumps(
                    dict(screens=[screen], cache='hit', **metadata)))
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
                manifest = json.loads((out / 'manifest.json').read_text())
                self.assertEqual(manifest['mode'], 'web')
                self.assertEqual(manifest['clock_ms'], 0)
                self.assertEqual([s['changed_bounds'] for s in manifest['screens']],
                                 [bounds, None])


if __name__ == '__main__':
    unittest.main()
