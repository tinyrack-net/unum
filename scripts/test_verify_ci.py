"""CI profile build contract. No Flutter, browser or network required."""

import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

import verify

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
        self.enterContext(patch.object(self.driver, 'flutter', return_value='flutter'))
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
        (tree / 'app/web').mkdir(parents=True)
        host = 'pod_host.js' if revision == 'base' else 'capsule_host.js'
        (tree / 'app/web/index.html').write_text(f'<script src="{host}"></script>')
        (tree / 'app/pubspec.lock').write_text(revision)

    def run_command(self, cmd, *, cwd, check):
        self.assertTrue(check)
        self.commands.append((cwd, cmd))
        if cmd[:3] == ['flutter', 'build', 'web']:
            host = 'pod_host.js' if cwd == self.exports['base'] else 'capsule_host.js'
            for name in ('main.dart.js', 'flutter_bootstrap.js', host,
                         'assets/FontManifest.json'):
                file = cwd / 'build/capture' / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(cwd.parent.name)
            (cwd / 'build/capture/index.html').write_bytes((cwd / 'web/index.html').read_bytes())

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

    def test_missing_declared_host_cannot_use_other_version(self):
        def wrong_host(cmd, **kwargs):
            self.run_command(cmd, **kwargs)
            if cmd[:3] == ['flutter', 'build', 'web']:
                web = kwargs['cwd'] / 'build/capture'
                (web / 'pod_host.js').rename(web / 'capsule_host.js')
        gate.sp.run.side_effect = wrong_host
        with self.assertRaisesRegex(SystemExit, 'Incomplete profile build'):
            gate.main()
        self.assertFalse(self.served)

    def test_merge_rejects_stale_or_ambiguous_entry_point(self):
        web = self.root / 'web'
        web.mkdir()
        build = self.root / 'build'
        (build / 'assets').mkdir(parents=True)
        for name in ('main.dart.js', 'flutter_bootstrap.js', 'assets/FontManifest.json',
                     'pod_host.js', 'capsule_host.js'):
            (build / name).write_text('built')
        current = '<script src="capsule_host.js"></script>'
        stale = '<script src="pod_host.js"></script>'
        (web / 'index.html').write_text(current)
        for bad in ('', stale, f'<!-- {current} -->', current + stale, current + current):
            (build / 'index.html').write_text(bad)
            self.assertIsNone(self.driver.web_digest(build, source=web))
        (build / 'index.html').write_text(current)
        (build / 'capsule_host.js').write_bytes(b'')
        self.assertIsNone(self.driver.web_digest(build, source=web))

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


class SharedTargets(unittest.TestCase):
    def test_runner_jobs_use_local_discovery_and_smoke_plan(self):
        desktop = (gate.ROOT / '.github/workflows/desktop.yml').read_text(encoding='utf-8')
        for workflow in (WORKFLOW, desktop):
            self.assertEqual(workflow.count('run: python scripts/verify.py test scripts\n'), 1)
            self.assertNotIn('unittest discover', workflow)
        with patch.object(verify, 'has_bash', return_value=True):
            steps = [cmd for _, cmd in verify.commands(['scripts'], False, local=True)]
        self.assertEqual(steps[:2], [
            ['env', 'UNUM_LOCAL_DISCOVERY=1', 'python3', '-m', 'unittest', 'discover', '-s', 'scripts', '-p', 'test_*.py'],
            ['python3', 'scripts/verify.py', 'test', '--plan', 'rust:unum-proto', 'flutter:loading'],
        ])
        self.assertIn(['bash', '-n', 'scripts/vault-check.sh'], steps)

    def test_flutter_job_checks_contracts_and_resolves_only_once(self):
        self.assertIn('run: xvfb-run -a python3 scripts/verify.py test dart l10n flutter:all', WORKFLOW)
        plan = list(verify.commands(['dart', 'l10n', 'flutter:all'], False))
        self.assertEqual(plan, [
            ('app', ['flutter', 'pub', 'get', '--enforce-lockfile']),
            ('app', ['flutter', 'gen-l10n']),
            ('app', ['dart', 'format', '--output=none', '--set-exit-if-changed', 'lib', 'test', 'integration_test']),
            ('.', ['python3', 'scripts/check_queries.py']),
            ('app', ['flutter', 'analyze', '--no-pub']),
            ('.', ['scripts/ui-check', '--strict']),
            ('app', ['flutter', 'test', '--no-pub']),
        ])

    def test_rust_format_once_without_losing_feature_isolation(self):
        self.assertIn('run: python3 scripts/verify.py check rust:all', WORKFLOW)
        self.assertEqual(list(verify.commands(['rust:all'], True)), [
            ('.', ['cargo', 'fmt', '--all', '--check']),
            ('.', ['cargo', 'clippy', '--locked', '--workspace', '--all-targets', '--', '-D', 'warnings']),
        ])
        plan = list(verify.commands(['rust:envd', 'rust:all', 'rust:envd'], False))
        self.assertCountEqual(plan, [
            ('.', ['cargo', 'fmt', '--all', '--check']),
            ('.', ['cargo', 'test', '--locked', '--workspace']),
            ('.', ['cargo', 'test', '-p', 'envd']),
        ])

    def test_full_widgets_skip_import_graph_but_preserve_other_reasons(self):
        with patch.object(verify, 'import_graph', side_effect=AssertionError):
            scope = verify.coverage(['app/lib/src/loading.dart', 'app/test/deleted_test.dart', 'scripts/test'])
        self.assertTrue({'flutter:all', 'surfaces', 'dart', 'scripts'} <= scope.keys())

    def test_change_discovery_unions_nul_paths_in_two_git_calls(self):
        def git(cmd, **kwargs):
            if cmd[1] == 'ls-files':
                return b'untracked file\0shared\0'
            self.assertEqual(cmd[1:], ['diff', '--no-renames', '--name-only', '-z', '--merge-base', 'refs/heads/main', '--'])
            return b'shared\0deleted\0'
        with patch.object(verify.sp, 'check_output', side_effect=git) as call:
            self.assertEqual(verify.changed(None), ['deleted', 'shared', 'untracked file'])
            self.assertEqual(call.call_count, 2)

    def test_only_missing_default_branch_can_fall_back(self):
        def git(cmd, **kwargs):
            if cmd[1] == 'ls-files':
                return b''
            if cmd[-2] == 'HEAD':
                return b'local\0'
            raise subprocess.CalledProcessError(128, cmd, stderr=b'bad revision')
        with patch.object(verify.sp, 'check_output', side_effect=git), patch.object(verify.sp, 'run') as probe:
            probe.return_value.returncode = 1
            self.assertEqual(verify.changed(None), ['local'])
            with self.assertRaises(subprocess.CalledProcessError):
                verify.changed('unknown')
            probe.return_value.returncode = 0
            with self.assertRaisesRegex(SystemExit, 'bad revision'):
                verify.changed(None)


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
