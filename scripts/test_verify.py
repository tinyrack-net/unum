import unittest

from verify import commands, select


class Plan(unittest.TestCase):
    def test_provider_editor(self):
        tasks = select(["app/lib/src/pages/provider_dialog.dart"])
        for task in ("capture:model.create", "capture:model.edit", "flutter:provider_submission", "ui-flows-phone"):
            self.assertIn(task, tasks)

    def test_decision_cards(self):
        for name in ("request_questions", "request_approval", "request_forms", "request_link", "action_facts"):
            tasks = select([f"app/lib/src/chat/{name}.dart"])
            for task in ("flutter:approval_decision", "flutter:request_forms", "ui-requests", "capture:chat.request.schedule"):
                self.assertIn(task, tasks)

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
            self.assertNotIn(cmd[0], ["cargo", "docker", "scripts/test.sh"])

    def test_contract_and_storage(self):
        self.assertIn("flutter:core_client", select(["crates/proto/src/lib.rs"]))
        self.assertTrue(
            {"external", "e2e"}.issubset(
                select(["crates/core/migrations/sqlite/1.sql"])
            )
        )

    def test_targets(self):
        self.assertEqual(
            list(commands(["e2e", "ui-requests*4"], False)),
            [(".", ["scripts/test.sh", "e2e", "ui-requests*4"])],
        )
        self.assertEqual(list(commands(["full"], False)), [(".", ["scripts/test.sh"])])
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
            list(commands(["ui-mcp"], False)), [(".", ["scripts/test.sh", "ui-mcp"])]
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
            select(["app/integration_test/pod_native.dart"]),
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
