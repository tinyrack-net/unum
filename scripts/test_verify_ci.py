"""CI profile build contract. No Flutter, browser or network required."""

import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

if __package__:
    from .ui import visual_gate as gate
else:
    from ui import visual_gate as gate


class VisualCI(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.enterContext(patch.object(gate, 'ROOT', self.root))
        self.enterContext(patch.dict(os.environ, GITHUB_SHA='merge'))
        self.enterContext(patch.object(sys, 'argv', [
            'visual_gate.py', 'base', 'head', '1.2.3', '--surface-python', 'surface-py']))
        self.commands = []
        self.exports = {}
        self.served = []
        self.enterContext(patch.object(sys, 'path', sys.path.copy()))
        self.driver = gate.load_driver()
        self.enterContext(patch.object(gate, 'load_driver', return_value=self.driver))
        self.enterContext(patch.object(gate, 'export', side_effect=self.export))
        self.enterContext(patch.object(gate.sp, 'run', side_effect=self.run_command))
        self.info = self.enterContext(patch.object(gate.sp, 'check_output', side_effect=[
            'merge', 'base head', b'{"frameworkVersion":"1.2.3"}']))
        self.enterContext(patch.object(gate, 'ThreadingHTTPServer', side_effect=self.server))
        self.enterContext(patch.object(gate.threading, 'Thread'))
        self.enterContext(patch.object(self.driver, 'build', side_effect=AssertionError('rebuild')))
        self.enterContext(patch.object(self.driver, 'shoot'))
        self.enterContext(patch.object(self.driver, 'validate_baseline'))
        self.results = self.enterContext(patch.object(self.driver, 'write_results',
                                                       side_effect=self.write_results))

    def export(self, revision, tree, flutter):
        self.exports[revision] = tree / 'app'
        (tree / 'app').mkdir(parents=True)
        (tree / 'app/pubspec.lock').write_text(revision)

    def run_command(self, cmd, *, cwd, check):
        self.assertTrue(check)
        self.commands.append((cwd, cmd))
        if cmd[:3] == ['flutter', 'build', 'web']:
            for name in ('index.html', 'main.dart.js', 'flutter_bootstrap.js', 'pod_host.js',
                         'assets/FontManifest.json'):
                file = cwd / 'build/capture' / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(cwd.parent.name)

    def server(self, address, handler):
        self.assertEqual(address, ('127.0.0.1', 0))
        self.served.append(handler.keywords['directory'])
        return nullcontext(Mock(server_port=12345))

    def write_results(self, args, specs, out, cache, start):
        self.assertEqual(set(args.device), {'desktop', 'tablet', 'mobile'})
        self.assertEqual(set(args.theme), {'light', 'dark'})
        self.assertEqual(len(specs), 6 * len(gate.SCENES))
        for spec in specs:
            device = Path(spec['file']).stem.rsplit('-', 2)[1]
            self.assertEqual(spec['touch'], device in ('mobile', 'tablet'))
        self.assertEqual(args.clock_ms, int(gate.CLOCK))
        self.assertEqual(args.check_pixels, len(self.served) == 2)
        if args.check_pixels:
            self.assertEqual(args.before, self.root / 'out/visual-gate/base')
        (out / 'manifest.json').write_text('{}')

    def test_independent_base_and_single_shared_merge(self):
        gate.main()
        base, merge = self.exports['base'], self.exports['merge']
        self.assertNotEqual(base, merge)
        self.assertEqual(self.served, [base / 'build/capture', merge / 'build/capture'])
        build = ('flutter build web --profile --no-pub --no-web-resources-cdn '
                 '--no-wasm-dry-run -t test/capture_scene.dart -o build/capture')
        get = 'flutter pub get --enforce-lockfile'.split()
        self.assertEqual(self.commands, [
            (base, get), (base, build.split()), (merge, get), (merge, build.split()),
            (self.root, ['surface-py', '-I', str(self.root / 'scripts/ui/surface_gate.py'),
                         str(self.served[1]), str(self.root / 'out/surfaces')]),
            (self.root, ['surface-py', '-I', str(self.root / 'scripts/ui/header_gate.py'),
                         str(self.served[1]), str(self.root / 'out/surfaces/headers')])])
        self.assertEqual(self.results.call_count, 2)
        self.assertIn(build, WORKFLOW)

    def test_wrong_merge_parents_or_sdk_stop_before_export(self):
        for values in (['head'], ['merge', 'head base'],
                       ['merge', 'base head', b'{"frameworkVersion":"other"}']):
            with self.subTest(values=values), self.assertRaises(SystemExit):
                self.info.side_effect = values
                gate.main()
        self.assertFalse(self.exports)

    def test_lock_drift_is_fatal(self):
        def change_lock(cmd, *, cwd, check):
            (cwd / 'pubspec.lock').write_text('changed')
        gate.sp.run.side_effect = change_lock
        with self.assertRaisesRegex(SystemExit, 'pubspec.lock'):
            gate.main()
        self.assertFalse(self.served)

    def test_surface_failure_is_not_ignored(self):
        def fail(cmd, **kwargs):
            if cmd[0] == 'surface-py':
                raise subprocess.CalledProcessError(1, cmd)
            self.run_command(cmd, **kwargs)
        gate.sp.run.side_effect = fail
        with self.assertRaises(subprocess.CalledProcessError):
            gate.main()
        self.assertEqual(len(self.served), 1)

    def test_pixel_failure_keeps_evidence_without_retry(self):
        def mismatch(args, *rest):
            self.write_results(args, *rest)
            if args.check_pixels:
                raise SystemExit('RGB pixel mismatch')
        self.results.side_effect = mismatch
        with self.assertRaisesRegex(SystemExit, 'RGB pixel mismatch'):
            gate.main()
        self.assertTrue((self.root / 'out/visual-gate/merge/manifest.json').is_file())
        self.assertEqual(self.results.call_count, 2)

    def test_merge_output_change_rejected(self):
        def mutate(cmd, **kwargs):
            self.run_command(cmd, **kwargs)
            if cmd[0] == 'surface-py':
                (Path(cmd[3]) / 'main.dart.js').write_text('different')
        gate.sp.run.side_effect = mutate
        with self.assertRaisesRegex(SystemExit, 'changed during surface'):
            gate.main()
        self.assertEqual(len(self.served), 1)


WORKFLOW = (gate.ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')


class Workflow(unittest.TestCase):
    def test_required_jobs_and_pr_boundary(self):
        flutter, rest = WORKFLOW.split('\n  flutter:\n')[1].split('\n  visual-gate:\n')
        visual, release = rest.split('\n  web:\n')
        self.assertIn('persist-credentials: false', flutter)
        self.assertIn("if: github.event_name == 'pull_request'", flutter)
        self.assertIn('git diff --quiet HEAD^1 HEAD', flutter)
        self.assertIn('scripts/ui/renderer_gate.py', flutter)
        self.assertIn('app/tool/capsule_storage.py', flutter)
        self.assertIn("if: steps.changes.outputs.compare != 'true'", flutter)
        self.assertIn("if: steps.changes.outputs.compare == 'true'", flutter)
        self.assertIn('--surface-python "$RUNNER_TEMP/surfaces/bin/python"', flutter)
        self.assertNotIn('download-artifact', flutter + visual)
        self.assertNotIn('secrets.', flutter + visual)
        self.assertIn("if: always() && github.event_name == 'pull_request'", visual)
        self.assertIn('needs: flutter', visual)
        self.assertIn('test "${{ needs.flutter.result }}" = success', visual)
        self.assertIn('flutter build web --release --no-pub --no-web-resources-cdn', release)
        self.assertIn("publish-preview:\n    if: needs.version.outputs.package == 'true'\n"
                      "    needs: [version, rust, flutter, images]", release)


if __name__ == '__main__':
    unittest.main()
