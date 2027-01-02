import unittest

from verify import commands, select


class Plan(unittest.TestCase):
    def test_split_modules_keep_contract_coverage(self):
        for path in ('app/lib/src/protocol/status.g.dart', 'scripts/ui/status.json'):
            self.assertTrue({'rust:unum-proto', 'flutter:app_protocol'} <= set(select([path])))
        for src in ('api/chat_stream', 'agent/execution', 'chat/persistence'):
            self.assertIn('queue', select([f'crates/core/src/{src}.rs']))
        self.assertIn('flutter:session_contract', select(['app/lib/src/session/authentication.dart']))
        self.assertIn('flutter:capsule_library', select(['app/lib/src/pages/capsule_viewer.dart']))

    def test_transition_scope_selects_only_synthetic_rehearsals(self):
        self.assertEqual(set(select(['tools/rebaseline/objects.py'])), {'scripts', 'external', 'rebaseline'})
        self.assertEqual(select(['tools/rebaseline/README.md']), [])
        self.assertEqual(list(commands(['rebaseline'], False)), [
            ('.', ['uv', 'run', '-q', 'tools/rebaseline/run.py', 'test']),
            ('.', ['uv', 'run', '-q', 'tools/rebaseline/test_objects.py']),
        ])

    def test_provider_editor(self):
        tasks = select(["app/lib/src/pages/provider_dialog.dart"])
        for task in ("capture:model.create", "capture:model.edit", "flutter:provider_submission", "ui-flows-phone"):
            self.assertIn(task, tasks)

    def test_decision_cards(self):
        for name in ("request_questions", "request_approval", "request_forms", "request_link", "action_facts"):
            tasks = select([f"app/lib/src/chat/{name}.dart"])
            for task in ("flutter:approval_decision", "flutter:request_forms", "ui-requests", "capture:chat.request.schedule"):
                self.assertIn(task, tasks)

    def test_desktop_build_scripts(self):
        for ext, suite in [('sh', 'desktop-linux'), ('ps1', 'desktop-windows')]:
            self.assertEqual(set(select([f'scripts/desktop-build.{ext}'])), {'scripts', suite})

    def test_docs(self):
        self.assertEqual(select(["README.md", "AGENTS.md"]), [])

    def test_settings_architecture(self):
        for path in ("app/lib/src/pages/mcp_page.dart", "app/lib/src/settings_framework.dart"):
            tasks = select([path])
            self.assertIn("flutter:settings_architecture", tasks)
            self.assertIn("flutter:ui_contracts", tasks)
            self.assertIn("flutter:control_size_policy", tasks)
            self.assertIn("flutter:layout_policy", tasks)

    def test_command_contracts(self):
        for owner in ("command_lane", "resource_actions", "settings_framework"):
            tasks = select([f"app/lib/src/{owner}.dart"])
            for suite in ("command_lane", "resource_actions", "mcp_command", "policy_refresh"):
                self.assertIn("flutter:" + suite, tasks)
        editor = select(["app/lib/src/editor.dart"])
        self.assertIn("flutter:mcp_token_submission", editor)
        self.assertIn("flutter:vault_replace_submission", editor)
        settings = select(["app/lib/src/settings_framework.dart"])
        self.assertIn("flutter:live_notes_capsules_schedules", settings)
        self.assertIn("flutter:schedule_history_retry", settings)

    def test_reduced_motion(self):
        for source in ("widgets", "chat/reply_fade", "files/gallery_motion", "chat/streaming_reply"):
            plan = select([f"app/lib/src/{source}.dart"])
            self.assertTrue({"flutter:reduced_motion", "flutter:all"}.intersection(plan), source)

    def test_first_use(self):
        for file, suite in [("chat/chat_page", "chat_first_use"), ("pages/mcp_editor", "mcp_first_use"),
                            ("pages/settings_page", "settings_first_search"), ("pages/connect_page", "first_connection"),
                            ("pages/schedule_editor", "schedule_limits")]:
            plan = select([f"app/lib/src/{file}.dart"])
            self.assertTrue({"flutter:" + suite, "flutter:all"}.intersection(plan), file)

    def test_chat_activity_geometry(self):
        for source in ("conversation_transcript", "streaming_reply", "transcript_extent", "transcript_scroll", "chat_layout"):
            plan = select([f"app/lib/src/chat/{source}.dart"])
            self.assertTrue({"flutter:chat_reconnect", "flutter:transcript_scroll", "flutter:transcript_surface",
                             "capture:chat.waiting", "capture:chat.running"}.issubset(plan))

    def test_ui(self):
        self.assertIn("capture:chat.queue", select(["app/lib/src/chat/queue_panel.dart"]))
        tasks = select(["app/lib/src/chat/streaming_reply.dart"])
        self.assertIn("capture:chat.streaming", tasks)
        for _, cmd in commands(tasks, False):
            self.assertNotIn(cmd[0], ["cargo", "docker", "scripts/integration.py"])

    def test_contract_and_storage(self):
        self.assertIn("flutter:core_client", select(["crates/proto/src/lib.rs"]))
        self.assertTrue(
            {"external", "e2e"}.issubset(
                select(["crates/core/migrations/0001_baseline.sql"])
            )
        )

    def test_targets(self):
        self.assertEqual(
            list(commands(["e2e", "ui-requests*4"], False)),
            [(".", ["scripts/integration.py", "e2e", "ui-requests*4"])],
        )
        self.assertEqual(list(commands(["full"], False)), [(".", ["scripts/integration.py", "--full"])])
        self.assertEqual(
            list(commands(["rust:envd"], True))[-1][1], ["cargo", "check", "-p", "envd"]
        )
        with self.assertRaises(SystemExit):
            list(commands(["ui-mcp*0"], False))

    def test_module_and_viewer_suites(self):
        self.assertIn("ui-files", select(["scripts/ui/file_viewer.py"]))
        self.assertTrue({"browser", "vault"}.issubset(select(["scripts/module_check.py"])))

    def test_suite(self):
        self.assertEqual(
            list(commands(["ui-mcp"], False)), [(".", ["scripts/integration.py", "ui-mcp"])]
        )


class Scope(unittest.TestCase):
    def test_shared_library_selects_its_importers(self):
        tasks = select(["app/lib/src/demo/demo_panel.dart"])
        self.assertNotIn("flutter:all", tasks)
        self.assertTrue(any(t.startswith("flutter:") for t in tasks))

    def test_turn_changes_exercise_real_clients(self):
        native = {"android", "desktop-linux", "desktop-windows"}
        self.assertTrue(native.issubset(select(["app/integration_test/page_turns.dart"])))
        for source in ("chat_page", "conversation_transcript", "transcript_scroll", "recent_transcripts"):
            tasks = select([f"app/lib/src/chat/{source}.dart"])
            self.assertTrue((native | {"ui-turns"}).issubset(tasks), source)

    def test_workflows_only_lint(self):
        tasks = select([".github/workflows/ci.yml"])
        self.assertEqual(tasks, ["workflows"])

    def test_platform_only(self):
        self.assertEqual(select(["app/ios/Runner/Info.plist"]), [])
        self.assertEqual(
            select(["app/integration_test/android_test.dart"]), ["android", "dart"]
        )

        self.assertEqual(
            select(["app/integration_test/capsule_native.dart"]),
            ["android", "dart", "desktop-linux", "desktop-windows"],
        )

    def test_fresh_worktree_generates_localizations(self):
        import verify

        missing = verify.Path("/nonexistent")
        orig = verify.L10N, verify.PACKAGE_CONFIG
        verify.L10N = verify.PACKAGE_CONFIG = missing
        try:
            cmds = [c for _, c in commands(["flutter:loading"], True)]
        finally:
            verify.L10N, verify.PACKAGE_CONFIG = orig
        self.assertEqual(
            cmds[:2],
            [["flutter", "pub", "get", "--enforce-lockfile"], ["flutter", "gen-l10n"]],
        )
        self.assertIn(["scripts/ui-check", "--strict"], cmds)


class LocalVerification(unittest.TestCase):
    def invoke(self, files, *args):
        import contextlib
        import io
        from unittest.mock import patch
        import verify

        output = io.StringIO()
        with patch.object(verify, 'changed', return_value=files), \
                patch('sys.argv', ['verify.py', *args]), \
                patch.object(verify.sp, 'run', side_effect=AssertionError('unexpected execution')), \
                contextlib.redirect_stdout(output):
            verify.main()
        return output.getvalue()

    def test_all_suites_deferred(self):
        from verify import SUITES, local_plan
        tasks, deferred = local_plan([*SUITES, 'compose', 'accounts', 'scripts'])
        self.assertEqual(tasks, ['accounts', 'scripts'])
        from verify import has_bash
        self.assertEqual(set(deferred), SUITES | {'compose', 'test_browser_compose'} |
                         (set() if has_bash() else {'bash-syntax'}))

    def test_migration_preserves_local_and_reports_external(self):
        files = ['crates/core/migrations/0001_baseline.sql']
        local = self.invoke(files, 'test', '--plan', '--base', 'main')
        self.assertIn('cargo test -p unum-core', local)
        self.assertIn('Deferred (not run): e2e external', local)
        self.assertIn('--with-docker --plan --base main', local)
        self.assertNotIn('scripts/integration.py', local)
        restored = self.invoke(files, 'test', '--plan', '--with-docker')
        self.assertIn('scripts/integration.py e2e external', restored)

    def test_native_local_and_opt_in(self):
        files = ['app/integration_test/page_turns.dart']
        plan = self.invoke(files, 'test', '--plan')
        self.assertIn('flutter analyze', plan)
        self.assertIn('Deferred (not run): android desktop-linux desktop-windows', plan)
        self.assertNotIn('scripts/integration.py', plan)
        from unittest.mock import patch
        for host, required in [('win32', 'desktop-windows'), ('linux', 'desktop-linux'), ('darwin', '')]:
            with patch('sys.platform', host), patch('platform.machine', return_value='x86_64'):
                preview = self.invoke(files, 'test', '--plan', '--with-docker')
                self.assertIn('Unavailable (not run):', preview)
                self.assertEqual(preview.splitlines()[-1], ('. scripts/integration.py android ' + required).strip())

    def test_cli_explicit_targets(self):
        for args in [('--profile', 'container', 'ui-requests*4', 'e2e'), ('--full',)]:
            plan = self.invoke([], 'test', '--plan', *args)
            self.assertIn('scripts/integration.py', plan)
            self.assertNotIn('Deferred', plan)

    def test_check_and_test_compose(self):
        files = ['deploy/compose.yaml', 'scripts/integration.py']
        for mode in ['check', 'test']:
            local = self.invoke(files, mode, '--plan')
            self.assertNotIn('docker compose', local)
            self.assertIn('UNUM_LOCAL_DISCOVERY=1', local)
            self.assertIn('test_browser_compose', local)
            restored = self.invoke(files, mode, '--plan', '--with-docker')
            self.assertIn('docker compose', restored)
            self.assertNotIn('UNUM_LOCAL_DISCOVERY', restored)

    def test_unsupported_mixed_request_fails_before_any_build(self):
        import contextlib
        import io
        from unittest.mock import patch
        for platform in ('darwin', 'win32'):
            with patch('sys.platform', platform), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as error:
                    self.invoke([], 'test', 'rust:unum-proto', 'queue', 'desktop-linux')
                self.assertEqual(error.exception.code, 2)
                self.assertIn('Unavailable (not run)', self.invoke([], 'test', '--plan', '--full'))

    def test_no_false_green(self):
        for files in [['deploy/Dockerfile'], ['unknown'], ['unknown', 'scripts/test']]:
            for mode in ['check', 'test']:
                self.assertIn('Incomplete scope', self.invoke(files, mode, '--plan'))
                with self.assertRaises(SystemExit) as error:
                    self.invoke(files, mode)
                self.assertEqual(error.exception.code, 2)
        self.assertNotIn('Deferred', self.invoke(['README.md'], 'test'))

    def test_workspace_keeps_isolated_package_features(self):
        tasks = select(['Cargo.lock', 'crates/envd/src/main.rs'])
        self.assertEqual([t for t in tasks if t.startswith('rust:')], ['rust:all', 'rust:envd'])
        self.assertIn('e2e', tasks)

    def test_gradle_reports_are_ignored(self):
        import subprocess
        self.assertEqual(subprocess.run([
            'git', 'check-ignore', '--no-index', '-q',
            'app/android/build/reports/problems/problems-report.html',
        ]).returncode, 0)
        self.assertIn('android', select(['app/android/app/build.gradle.kts']))

    def test_filter_requires_explicit_quick_flutter_target(self):
        import contextlib
        import io
        for args in [('test', '--full', 'external'), ('test', '--quick'), ('check', '--quick', 'flutter:loading'),
                     ('test', '--quick', 'e2e'), ('test', '--quick', '--full'),
                     ('test', 'flutter:loading', '--plain-name', 'note'),
                     ('test', '--quick', 'rust:envd', '--plain-name', 'note')]:
            with self.subTest(args=args), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.invoke([], *args, '--plan')
        plan = self.invoke([], 'test', '--quick', '--plain-name', 'note search', 'flutter:loading', '--plan')
        self.assertIn('test/loading_test.dart --plain-name=note search', plan)
