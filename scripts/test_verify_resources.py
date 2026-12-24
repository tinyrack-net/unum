"""Check suite resource declarations without Docker or a host SDK."""

import unittest

from integration_resources import SUITE_RESOURCES, describe, requirements
from integration_suites import ENVD_SUITES, SUITES


class SuiteResources(unittest.TestCase):
    def test_each_leaf_has_an_explicit_plan(self):
        self.assertEqual(set(SUITE_RESOURCES), SUITES)
        for name in SUITES:
            with self.subTest(name=name):
                text = describe(name)
                self.assertEqual(text.splitlines(), [text])
                self.assertEqual(describe(name + '*2'), text)
                self.assertEqual('Playwright' in text, name.startswith('ui-'))
                self.assertEqual('Chromium' in text, name in ('browser', 'ui-browser', 'e2e'))
        with self.assertRaises(ValueError):
            describe('unknown')

    def test_no_accidental_fixture_fanout(self):
        def using(field):
            return {name for name in SUITES if getattr(requirements(name), field)}

        self.assertEqual(using('browser'), {'browser', 'ui-browser', 'e2e'})
        self.assertEqual(using('test_site'), {'browser', 'ui-browser', 'e2e'})
        self.assertEqual(using('module'), {'browser'})
        self.assertEqual(using('mcp_ttl'), {'e2e', 'mcp-refresh', 'ui-mcp'})
        self.assertEqual(using('native_module'), {'vault'})
        self.assertEqual(using('native_envd'), {'e2e'})
        self.assertEqual(using('external'), {'external'})
        self.assertEqual(using('envd'), ENVD_SUITES)
        self.assertEqual(ENVD_SUITES, {'e2e', 'ui-context', 'ui-projects', 'ui-requests', 'ui-subagents', 'ui-tour'})
        self.assertEqual(SUITES - using('mock_llm'), {
            'browser', 'vault', 'mcp-refresh', 'ui-motion', 'ui-models', 'ui-drop', 'ui-flows-phone',
        })

    def test_preview_distinguishes_external_and_module_helpers(self):
        self.assertIn('PostgreSQL', describe('external'))
        self.assertIn('Moto S3', describe('external'))
        self.assertIn('test-module', describe('browser'))
        self.assertNotIn('test-module', describe('ui-browser'))
        self.assertIn('test-envd', describe('ui-projects'))
        self.assertIn('MCP', describe('mcp-refresh'))
        self.assertIn('test_site', describe('e2e'))
        self.assertIn('mock_llm', describe('desktop-linux'))
