"""Browser-independent checks for the offline renderer gate."""

import base64
import json
import re
import unittest

if __package__:
    from .ui import renderer_gate as gate
else:
    from ui import renderer_gate as gate


class RendererGate(unittest.TestCase):
    def test_packaged_shell(self):
        html = gate.shell()
        data = re.findall(r'<script data-bundle="([^"]+)">', html)
        self.assertEqual(len(data), 1)
        self.assertEqual(json.loads(base64.b64decode(data[0], validate=True)), gate.BUNDLE)
        self.assertIs(gate.BUNDLE['internet'], False)
        self.assertNotIn(gate.BUNDLE['js'], html)
        self.assertNotIn('/*ACTION*/null', html)
        self.assertNotIn('/*LAYOUT*/null', html)
        self.assertIn("connect-src 'none'", html)
        for name in ('capsule_host', 'capsule_action', 'capsule_layout'):
            source = (gate.APP / 'web' / f'{name}.js').read_text(encoding='utf-8')
            self.assertIn(source.replace('</script>', r'<\/script>'), html)

    def test_only_fixture_packet_gets_a_reply(self):
        packet = [1, 'POST', '/api/state', '{"value":"확인"}', 'application/json']
        data = gate.reply(json.dumps(packet))
        self.assertEqual(json.loads(base64.b64decode(data)), [200, 'application/json', '{"value":"완료"}'])
        for index, value in enumerate([2, 'GET', 'https://renderer.invalid/', None, 'text/plain']):
            changed = packet.copy()
            changed[index] = value
            with self.subTest(index=index), self.assertRaises(AssertionError):
                gate.reply(json.dumps(changed))

    def test_completion_requires_actions_and_layout(self):
        info = {**gate.SIZE, 'errors': [], 'warnings': [], 'actionsOk': True,
                'actions': [{'step': i, 'ok': True} for i in (1, 2, 3)],
                'text': 'Save 완료', 'layout': [{'id': 'result', 'width': 160}]}
        gate.diagnostics('done:' + json.dumps(info))
        with self.assertRaises(AssertionError):
            gate.diagnostics('stopped')
        for change in [{'actions': []}, {'actionsOk': False}, {'errors': ['script error']},
                       {'warnings': ['offline']}, {'layout': []}, {'text': 'Save'}, {'width': 0}]:
            with self.subTest(change=change), self.assertRaises(AssertionError):
                gate.diagnostics('done:' + json.dumps(info | change))


if __name__ == '__main__':
    unittest.main()
