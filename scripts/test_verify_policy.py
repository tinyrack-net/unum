"""Selection contracts: assert commands as well as intermediate task names."""
import contextlib
import io
from pathlib import Path
import unittest
from unittest.mock import patch

import verify
import verify_policy as policy


def run_plan(files, *flags):
    output = io.StringIO()
    with patch.object(verify, 'changed', return_value=files), \
         patch('sys.argv', ['verify.py', 'test', '--plan', *flags]), \
         patch.object(verify.sp, 'run', side_effect=AssertionError('unexpected process')), \
         contextlib.redirect_stdout(output):
        verify.main()
    return output.getvalue()


class Policy(unittest.TestCase):
    def test_all_existing_widget_tests_select_themselves(self):
        for path in Path('app/test').glob('*_test.dart'):
            with self.subTest(path=path):
                tasks = verify.select([path.as_posix()])
                self.assertEqual(tasks, ['dart', 'flutter:' + path.stem.removesuffix('_test')])
                cmds = [cmd for _, cmd in verify.commands(tasks, False) if cmd[:2] == ['flutter', 'test']]
                self.assertEqual(len(cmds), 1)
                self.assertIn('test/' + path.name, cmds[0])

    def test_file_shell_not_instrumentation(self):
        for flags in [(), ('--iterate',)]:
            plan = run_plan(['app/test/file_shell_test.dart'], *flags)
            self.assertIn('app flutter test test/file_shell_test.dart', plan)
            self.assertNotIn('demo_test', plan)
            self.assertNotIn('scripts/capture', plan)
            plan = run_plan(['app/lib/src/pages/file_shell.dart'], '--why', *flags)
            for test in ('file_shell', 'static_html'):
                self.assertIn('test/' + test + '_test.dart', plan)
            self.assertIn('domain contract', plan)
            self.assertIn('Deferred (not run): android desktop-linux desktop-windows', plan)
            self.assertNotIn('settings.model', plan)
            self.assertNotIn('scripts/ui/renderer_gate.py', plan)

    def test_renderer_dependencies_and_real_capture_helpers(self):
        for path in policy.RENDERER_INPUTS:
            self.assertTrue(Path(path).is_file(), path)
            self.assertIn('browser', verify.select([path]))
            self.assertIn('scripts/ui/renderer_gate.py', run_plan([path], '--iterate'))
        for path in policy.FILE_SHELL_INPUTS:
            self.assertTrue(Path(path).is_file(), path)
            tasks = verify.select([path])
            self.assertTrue('flutter:file_shell' in tasks or 'flutter:all' in tasks, path)
        for path in policy.CAPTURE_HELPERS:
            self.assertTrue(Path(path).is_file(), path)
            self.assertIn('capture:chat.new', verify.select([path]))

    def test_domain_rules_exist_and_skip_unrelated_screens(self):
        for rel, names in policy.DOMAIN.items():
            path = 'app/lib/src/' + rel
            self.assertTrue(Path(path).is_file(), path)
            tasks = verify.select([path])
            self.assertTrue(policy.flutter(names).issubset(tasks), path)
            self.assertFalse(any(t.startswith('capture:') or t == 'surfaces' for t in tasks), path)
            self.assertIn('flutter:layout_policy', tasks)
            for target in tasks:
                if target.startswith('flutter:'):
                    verify.widgets(target.partition(':')[2])

    def test_leaf_keeps_settings_and_relevant_contracts(self):
        for stem, tests in policy.PAGE_TESTS.items():
            path = 'app/lib/src/pages/' + stem + '.dart'
            tasks = verify.select([path])
            self.assertTrue(policy.flutter(tests + ' ' + policy.SETTINGS_CONTRACTS).issubset(tasks), path)
            self.assertIn('surfaces', tasks)
        plan = run_plan(['app/lib/src/pages/provider_dialog.dart'], '--iterate')
        for test in ('note_layout', 'about_page', 'auth_page', 'demo_scenarios'):
            self.assertNotIn(f'test/{test}_test.dart', plan)
        self.assertIn('test/provider_submission_test.dart', plan)
        self.assertIn('test/demo_test.dart', plan)

    def test_audit_and_legacy_groups(self):
        for target in ('demo', 'settings', 'chat'):
            self.assertIn('test/demo_scenarios_test.dart', verify.widgets(target))
        for path in ['app/lib/src/widgets.dart', 'app/lib/src/demo/demo_panel.dart',
                     'app/test/surface_audit.dart', 'app/lib/src/settings_framework.dart']:
            self.assertIn('flutter:demo_scenarios', verify.select([path]))

    def test_mixed_changes_are_additive(self):
        paths = ['app/lib/src/device/wsl_discovery.dart', 'app/lib/src/pages/provider_dialog.dart',
                 'app/test/file_shell_test.dart', 'crates/core/src/db.rs']
        together = verify.coverage(paths)
        for path in paths:
            self.assertTrue(set(verify.coverage([path])).issubset(together))
        self.assertEqual(together, verify.coverage(paths[::-1]))
        focused = verify.iteration(together)
        self.assertTrue({'flutter:file_shell', 'flutter:wsl', 'flutter:provider_submission',
                         'external', 'e2e', 'desktop-windows'}.issubset(focused))
        self.assertIn('surfaces', together)
        self.assertNotIn('surfaces', focused)
        self.assertLessEqual(focused.keys(), together.keys())

    def test_iteration_reports_gaps_and_never_takes_explicit_scope(self):
        plan = run_plan(['app/lib/src/loading.dart'], '--iterate', '--why')
        self.assertIn('Final local only (not run):', plan)
        self.assertIn('direct import', plan)
        self.assertIn('transitive import', plan)
        self.assertIn('test/loading_test.dart', plan)
        self.assertNotIn('. scripts/capture', plan)
        for flag in ['--full', '--with-docker', '--quick', 'queue']:
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                run_plan([], '--iterate', flag)

    def test_script_scope_and_resources(self):
        self.assertIn('external', verify.select(['scripts/wal_probe.py']))
        self.assertEqual(verify.select(['scripts/integration_clean.py']), ['scripts'])
        for name in ('browser', 'vault'):
            self.assertIn(name, verify.select([f'scripts/{name}_check.py']))
        plan = run_plan([], '--profile', 'container', 'queue', 'browser')
        self.assertIn('Resources queue:', plan)
        self.assertIn('Chromium/CDP', plan)

    def test_part_parent_and_final_audit(self):
        page = 'app/lib/src/pages/capsule_management.dart'
        for flags in [(), ('--iterate',)]:
            self.assertIn('test/capsule_management_test.dart', run_plan([page], *flags))
        self.assertIn('test/demo_scenarios_test.dart', run_plan([page]))
        self.assertIn('capture:settings.capsules', run_plan([page]))
        self.assertNotIn('capture:settings.model', run_plan([page]))
        self.assertNotIn('test/demo_scenarios_test.dart', run_plan([page], '--iterate'))

    def test_web_login_contract_and_consumers(self):
        from ui.account_fixture import account
        self.assertTrue({'ui-models', 'ui-motion'} <= set(verify.select(['scripts/ui/account_fixture.py'])))
        self.assertEqual(set(account()), {'id', 'email', 'display_name', 'role', 'status', 'has_password', 'has_oidc'})
        self.assertEqual(account()['status'], 'active')
        for name in ['motion', 'chat_models', 'chat_perf', 'goal', 'demo', 'tour']:
            self.assertIn("'/api/me': fixture_account()", Path(f'scripts/ui/{name}.py').read_text(encoding='utf-8'))

    def test_unknown_or_deleted_source_falls_back(self):
        for path in ('app/lib/src/removed.dart', 'app/test/deleted_test.dart'):
            self.assertIn('flutter:all', verify.iteration(verify.coverage([path])))
