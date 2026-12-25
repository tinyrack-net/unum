import io
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import verify


class ChatReconnectFocus(unittest.TestCase):
    def plan(self, *options):
        argv = ['verify.py', 'test', '--plan', 'flutter:chat_reconnect', *options]
        with patch('sys.argv', argv), redirect_stdout(io.StringIO()) as output:
            verify.main()
        return [line for line in output.getvalue().splitlines() if line.startswith('app flutter test ')]

    def test_default_runs_whole_file(self):
        self.assertEqual(self.plan(), ['app flutter test test/chat_reconnect_test.dart'])

    def test_plain_name_still_selects_by_description(self):
        self.assertEqual(self.plan('--quick', '--plain-name', 'goal opens locally'), [
            'app flutter test test/chat_reconnect_test.dart --plain-name=goal opens locally',
        ])

    def test_chat_goal_tag_membership(self):
        path = Path(__file__).resolve().parents[1] / 'app/test/chat_reconnect_test.dart'
        cases = path.read_text(encoding='utf-8').split("testWidgets('")[1:]
        self.assertCountEqual([case.split("'", 1)[0] for case in cases if "tags: 'chat_goal'" in case], [
            'goal layer shares the dock with queue on mobile and controls the running goal',
            'goal opens locally, starts once and reconnect replaces state without replay',
            'starting another goal when $status',
            'a goal change during confirmation keeps the command without replacing anything',
        ])
