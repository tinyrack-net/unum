import unittest

from verify import commands, select


class Plan(unittest.TestCase):
    def test_docs(self):
        self.assertEqual(select(["README.md", "AGENTS.md"]), [])

    def test_ui(self):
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

    def test_suite(self):
        self.assertEqual(
            list(commands(["ui-mcp"], False)), [(".", ["scripts/test.sh", "ui-mcp"])]
        )
