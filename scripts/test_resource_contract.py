"""Guard the wire policy and previously removed declaration limits."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def source(name):
    return (ROOT / name).read_text(encoding="utf8")


class ResourceContract(unittest.TestCase):
    def test_policy_matches_demo(self):
        proto = source("crates/proto/src/runtime.rs")
        demo = source("app/lib/src/demo/demo_session.dart")
        fields = re.findall(r'\w+\s*=>\s*\("(\w+)",(\d+),(\d+),(\d+),"(\w+)"\)', proto)
        self.assertEqual(len(fields), 17)
        for key, value, low, high, unit in fields:
            self.assertIn(f"('{key}', {value}, {low}, {high}, '{unit}')", demo)

    def test_removed_caps(self):
        for module in ('runtime', 'runtime/project', 'runtime/capsules', 'runtime/refresh'):
            code = source(f'crates/core/src/{module}.rs')
            self.assertNotRegex(code, r'\b(?:origins|blockers|tools|calls|read|write|fetch|files)\.len\(\)\s*<=?\s*\d+')
            self.assertNotIn("matches('<').count()", code)
        self.assertFalse((ROOT / 'crates/runtime/src/pod_db.rs').exists())
        self.assertNotIn('rusqlite', source('crates/runtime/Cargo.toml'))
        self.assertNotIn('pod_db', source('crates/proto/src/runtime.rs'))

    def test_fault_messages(self):
        proto = source('crates/proto/src/runtime.rs')
        for root in ('crates/core/src/runtime', 'crates/runtime/src'):
            for path in (ROOT / root).rglob('*.rs'):
                for code in re.findall(r'check_bytes\(\s*"([A-Z_]+)"', source(path)):
                    self.assertIn(f'"{code}"', proto.split('pub fn message(&self)')[1].split('impl std::fmt')[0])
