"""No container, live pairing, or Docker daemon is used in these tests."""
import io
import json
import os
import sys
import unittest
from unittest.mock import patch

from integration_build import prerequisites
from integration_suites import ENVD_SUITES, unsupported
from ui import env_fixture
from verify_runner import resources


class PortableFixture(unittest.TestCase):
    def test_no_host_artifacts_for_ui(self):
        for platform in ('linux', 'darwin', 'win32'):
            with patch.object(sys, 'platform', platform):
                for suite in ENVD_SUITES:
                    with self.subTest(platform=platform, suite=suite):
                        self.assertIsNone(unsupported(suite))
                        jobs = prerequisites([suite, suite], False, {})
                        self.assertEqual(jobs['images'][0][1].count('deploy/compose.envd-test.yaml'), 1)
                        self.assertEqual('envd' in jobs, suite == 'e2e')
                        self.assertEqual(resources(['scripts/integration.py', suite]),
                                         ('rust',) if suite == 'e2e' else ())

    def test_scoped_local_image(self):
        base = 'http://127.0.0.1:12345'
        tag = '0123456789ab-0123456789abcdef'
        env = dict(BASE=base, STACK=f'unum-{tag}-1', UNUM_IMAGE_TAG='verify-' + tag)
        responses = [[], {'pairing_token': 'fixture-only'}, [{'name': env_fixture.NAME, 'state': 'connected'}]]
        with patch.dict(os.environ, env, clear=True), patch('urllib.request.urlopen') as api, \
                patch('subprocess.run') as docker:
            api.side_effect = [io.BytesIO(json.dumps(r).encode()) for r in responses]
            env_fixture.pair(base, 'mock')
            docker.assert_called_once()
            args = docker.call_args.args[0]
            self.assertEqual(args[-1], 'unum-test-envd:verify-' + tag)
            self.assertIn('--pull=never', args)
            self.assertNotIn('--mount', args)
            self.assertNotIn('fixture-only', args)
            self.assertEqual(docker.call_args.kwargs['env']['ENVD_TOKEN'], 'fixture-only')

    def test_cross_run_rejected_before_pairing(self):
        base = 'http://127.0.0.1:12345'
        with patch.dict(os.environ, BASE=base, STACK='unum-0123456789ab-0123456789abcdef-1',
                        UNUM_IMAGE_TAG='other'), patch('urllib.request.urlopen') as api:
            with self.assertRaises(ValueError):
                env_fixture.pair(base, 'mock')
            api.assert_not_called()
