"""Exercise integration planning without invoking Docker, Cargo or an SDK."""

import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from integration_build import prerequisites
from verify_host import native


class IntegrationBuild(unittest.TestCase):
    def test_repeated_suites_share_images_and_fixtures(self):
        env = {'ENV_FILE': 'empty file', 'UNUM_IMAGE_TAG': 'isolated'}
        jobs = prerequisites(['browser', 'vault*2', 'browser', 'e2e', 'e2e'], False, env.copy())
        self.assertEqual(jobs, {
            'images': [('.', ['docker', 'compose', '--env-file', os.devnull, '-f',
                              'deploy/compose.yaml', '-f', 'deploy/compose.envd-test.yaml',
                              '-f', 'deploy/compose.module-test.yaml', 'build', '--build-arg', 'WEB_STAGE=no-web',
                              'core', 'browser', 'test-envd', 'test-module'],
                        {'ENV_FILE': 'empty file'})],
            'module-check': [('.', ['cargo', 'build', '-p', 'unum-core', '--example', 'module_check'], {})],
            'envd': [('.', ['cargo', 'build', '-p', 'envd'], {})],
        })

    def test_web_and_envd_selection_are_independent(self):
        for name in ('ui-projects', 'ui-tour', 'ui-subagents', 'ui-context', 'ui-requests',
                     'ui-tour-settings', 'ui-files', 'queue', 'external', 'android', 'desktop-windows'):
            with self.subTest(name=name):
                jobs = prerequisites([name], False, {})
                need_envd = name in ('ui-projects', 'ui-tour', 'ui-subagents', 'ui-context', 'ui-requests')
                self.assertEqual(set(jobs), {'images'})
                self.assertEqual('deploy/compose.envd-test.yaml' in jobs['images'][0][1], need_envd)
                self.assertEqual('WEB_STAGE=no-web' in jobs['images'][0][1], not name.startswith('ui-'))

    def test_build_targets_are_explicit_and_union_only_requested_services(self):
        for names, targets in [
            (['queue', 'vault', 'external', 'desktop-windows'], ['core']),
            (['ui-projects', 'ui-mcp'], ['core', 'test-envd']),
            (['ui-browser', 'ui-browser'], ['core', 'browser']),
            (['browser'], ['core', 'browser', 'test-module']),
            (['queue', 'e2e'], ['core', 'browser', 'test-envd']),
        ]:
            with self.subTest(names=names):
                cmd = prerequisites(names, False, {})['images'][0][1]
                args = cmd[cmd.index('build') + 1:]
                flags = [] if any(n.startswith('ui-') for n in names) else ['--build-arg', 'WEB_STAGE=no-web']
                self.assertEqual(args, flags + targets)

    @patch('verify_host.shutil.which', return_value=None)
    def test_linux_desktop_shared_outputs(self, _which):
        for full in (False, True):
            with self.subTest(full=full), patch('sys.platform', 'linux'), \
                    patch('integration_build.native', side_effect=lambda cmd: native(cmd, windows=False)):
                jobs = prerequisites(['desktop-linux', 'desktop-linux', 'ui-tour', 'vault'], full, {})
                steps = jobs['flutter' if full else 'desktop-build']
                commands = [cmd for _, cmd, _ in steps]
                all_commands = [cmd for job in jobs.values() for _, cmd, _ in job]
                for cmd in (['cargo', 'build', '-p', 'unum-core'],
                            ['cargo', 'build', '--release', '-p', 'envd'],
                            ['flutter', 'build', 'linux', '--debug', '-t', 'integration_test/desktop_test.dart']):
                    self.assertEqual(all_commands.count(cmd), 1)
                    self.assertIn(cmd, commands)
                self.assertEqual(steps[-1][0], 'app')
                self.assertEqual(commands[-1][:2], ['flutter', 'build'])
                self.assertEqual(steps[-1][2]['UNUM_SERVER'], str(Path('target/debug/unum-server').resolve()))
                self.assertEqual(all_commands.count(['flutter', 'test']), int(full))
                if full:
                    self.assertIn(['flutter', 'test'], commands[:-1])
                    self.assertEqual(set(jobs), {'images', 'rust', 'flutter', 'query-boundary', 'renderer'})

    def test_full_native_hosts_without_linux_desktop(self):
        for platform in ('win32', 'darwin', 'linux'):
            windows = platform == 'win32'
            with self.subTest(platform=platform), patch('sys.platform', platform), \
                    patch('verify_host.shutil.which', return_value=None), \
                    patch('integration_build.native', side_effect=lambda cmd: native(cmd, windows=windows)), \
                    patch('integration_build.Path.exists', return_value=False):
                env = {'CARGO_TARGET_DIR': 'isolated target'}
                jobs = prerequisites(['ui-files', 'browser', 'e2e'], True, env)
                self.assertEqual(env, {'CARGO_TARGET_DIR': 'isolated target'})
                self.assertEqual(jobs['query-boundary'], [('.', [sys.executable, 'scripts/check_queries.py'], {})])
                self.assertEqual([cmd[1] for _, cmd, _ in jobs['rust']],
                                 ['fmt', 'clippy', 'test', 'build', 'build', 'build'])
                flutter = 'flutter.bat' if windows else 'flutter'
                self.assertEqual([cmd[:2] for _, cmd, _ in jobs['flutter']], [
                    ['cargo', 'build'], [flutter, 'pub'], [flutter, 'gen-l10n'],
                    ['dart.bat' if windows else 'dart', 'format'], [flutter, 'analyze'],
                    [sys.executable, 'scripts/ui_check.py'], [flutter, 'test'],
                ])
                exe = 'unum-server.exe' if windows else 'unum-server'
                self.assertEqual(jobs['flutter'][-1][2], {
                    'UNUM_TEST_SERVER': str(Path('isolated target').resolve() / 'debug' / exe),
                })
