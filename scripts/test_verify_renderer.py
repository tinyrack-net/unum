"""Browser-independent checks for the offline renderer gate."""

import json
import unittest

if __package__:
    from .ui import renderer_gate as gate
else:
    from ui import renderer_gate as gate


class RendererGate(unittest.TestCase):
    def test_only_fixture_packet_gets_a_reply(self):
        packet = [1, 'POST', '/api/state', '{"value":"확인"}', 'application/json']
        data = gate.reply(json.dumps(packet))
        self.assertEqual(json.loads(data), [200, 'application/json', '{"value":"완료"}'])
        for index, value in enumerate([2, 'GET', 'https://renderer.invalid/', None, 'text/plain']):
            changed = packet.copy()
            changed[index] = value
            with self.subTest(index=index), self.assertRaises(AssertionError):
                gate.reply(json.dumps(changed))

    def test_layout_requires_rendered_result(self):
        info = {**gate.SIZE, 'overflowX': False, 'text': 'Save 완료',
                'layout': [{'id': 'result', 'width': 160}]}
        gate.diagnostics(info)
        for change in [{'overflowX': True}, {'layout': []}, {'text': 'Save'}, {'width': 0}]:
            with self.subTest(change=change), self.assertRaises(AssertionError):
                gate.diagnostics(info | change)


if __name__ == '__main__':
    unittest.main()
