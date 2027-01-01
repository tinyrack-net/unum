import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from xml.etree import ElementTree as ET

from android_fcm import analyzer, normalize, prepare

from next_version import advance
from verify_published import verify
from select_run import MAC, NOT_ACQUIRED, REQUIRED, choose, confirm, eligible


class AndroidFcmTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.xml = self.root / 'client.xml'
        self.client = {
            'client_info': {'android_client_info': {'package_name': 'net.tinyrack.unum'},
                            'mobilesdk_app_id': '1:123:android:abcdef'},
            'api_key': [{'current_key': 'AIza' + 'x' * 35}],
        }
        self.config = {'project_info': {'project_id': 'unum-connect-production', 'project_number': '123'},
                       'client': [self.client]}

    def test_client_resources_only(self):
        self.client['services'] = {'unused': 'ignored'}
        prepare(json.dumps(self.config), self.xml)
        self.assertEqual({r.attrib['name']: r.text for r in ET.parse(self.xml).getroot()}, {
            'google_app_id': '1:123:android:abcdef', 'google_api_key': 'AIza' + 'x' * 35,
            'gcm_defaultSenderId': '123', 'project_id': 'unum-connect-production',
        })

    def test_invalid_config_never_echoes_input_or_writes_resources(self):
        raw = json.dumps(self.config)
        for invalid in ['', '{', 'null', '{"type":"service_account"}', raw.replace('production', 'dev'),
                        raw.replace('123:android', '321:android'), raw.replace('net.tinyrack.unum', 'other'),
                        raw.replace('AIza', '<bad>'), json.dumps(dict(self.config, client=[self.client] * 2))]:
            with self.assertRaises(SystemExit) as error:
                prepare(invalid, self.xml)
            self.assertEqual(str(error.exception), 'Missing or invalid production Android client configuration')
            self.assertFalse(self.xml.exists())

    @patch.dict('os.environ', {'ANDROID_HOME': '/sdk'})
    @patch('android_fcm.shutil.which')
    def test_resolves_sdk_tool_without_global_path(self, which):
        expected = str(Path('/sdk/cmdline-tools/latest/bin'))
        which.return_value = 'sdk-tool'
        self.assertEqual(analyzer(), 'sdk-tool')
        which.assert_called_once_with('apkanalyzer', path=expected)

    @patch('android_fcm.subprocess.check_output')
    def test_signing_input_requires_fcm(self, analyze):
        apk = self.root / 'app-githubfcm-release.apk'
        target = self.root / 'app-github-release.apk'
        apk.write_bytes(b'synthetic')
        analyze.return_value = b'<manifest><application/></manifest>'
        with self.assertRaises(SystemExit):
            normalize(self.root)
        analyze.return_value = (b'<manifest xmlns:android="http://schemas.android.com/apk/res/android">'
                                b'<application><service android:name="net.tinyrack.unum.push.UnumMessagingService"/>'
                                b'</application></manifest>')
        normalize(self.root)
        self.assertEqual(target.read_bytes(), b'synthetic')
        apk.write_bytes(b'conflict')
        with self.assertRaises(SystemExit):
            normalize(self.root)
        self.assertEqual(target.read_bytes(), b'synthetic')


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.repo = 'tinyrack-net/unum'
        self.run = dict(id=1, status='completed', conclusion='success', event='push',
                        head_branch='main', head_repository={'full_name': self.repo},
                        head_sha='a' * 40, path='.github/workflows/ci.yml')

    def test_published_asset_digests(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            digest = hashlib.sha256(b'package').hexdigest()
            manifest = json.dumps(dict(version='1.0.0', commit='abc', sha256={'app.zip': digest})).encode()
            (root / 'release.json').write_bytes(manifest)
            manifest_digest = hashlib.sha256(manifest).hexdigest()
            sums = f'{digest}  app.zip\n{manifest_digest}  release.json\n'.encode()
            (root / 'SHA256SUMS').write_bytes(sums)
            assets = [dict(name=name, digest='sha256:' + value) for name, value in (
                ('app.zip', digest), ('release.json', manifest_digest), ('SHA256SUMS', hashlib.sha256(sums).hexdigest()))]
            verify(root, 'v1.0.0', 'abc', assets)
            with self.assertRaises(ValueError):
                verify(root, 'v1.0.0', 'abc', assets[1:])
            with self.assertRaises(ValueError):
                verify(root, 'v1.0.0', 'wrong', assets)
            (root / 'SHA256SUMS').write_bytes(sums + sums)
            with self.assertRaises(ValueError):
                verify(root, 'v1.0.0', 'abc', assets)

    def test_trusted_main_only(self):
        self.assertTrue(eligible(self.run, self.repo))
        for change in [dict(event='pull_request'), dict(head_branch='other'),
                       dict(head_repository={'full_name': 'other/unum'}), dict(conclusion='cancelled'),
                       dict(path='another.yml'), dict(event='workflow_dispatch', actor={'login': 'user'})]:
            self.assertFalse(eligible(self.run | change, self.repo))
        bot = dict(event='workflow_dispatch', actor={'login': 'github-actions[bot]'})
        self.assertTrue(eligible(self.run | bot, self.repo))

    def test_auto_and_explicit_selection(self):
        artifact = dict(name='server-release', expired=False)
        responses = {
            'actions/workflows/ci.yml/runs?branch=main&status=completed&per_page=100': {
                'workflow_runs': [self.run | dict(event='pull_request'), self.run, self.run | dict(id=2)]},
            'actions/runs/2': self.run | dict(id=2),
            'actions/runs/1/artifacts?name=server-release': {'artifacts': [artifact]},
            'actions/runs/2/artifacts?name=server-release': {'artifacts': [artifact]},
        }
        self.assertEqual(choose(self.repo, '', responses.get)['id'], 1)
        self.assertEqual(choose(self.repo, '2', responses.get)['id'], 2)
        artifact['expired'] = True
        for value in ['', '2', '../3']:
            with self.assertRaises(SystemExit):
                choose(self.repo, value, responses.get)

    def test_defer_only_an_unassigned_hosted_mac(self):
        run = self.run | dict(conclusion='failure')
        mac = dict(id=33, name=MAC, status='completed', conclusion='cancelled',
                   labels=['macos-latest'], runner_id=0, runner_name='', steps=[])
        required = [dict(name=name, status='completed', conclusion='success') for name in REQUIRED]
        jobs = [mac, *required, dict(name='envd', status='completed', conclusion='skipped')]
        page = dict(total_count=len(jobs), jobs=jobs)
        failure = dict(annotation_level='failure', message=NOT_ACQUIRED)
        responses = {
            'actions/workflows/ci.yml/runs?branch=main&status=completed&per_page=100': {'workflow_runs': [run]},
            'actions/runs/1': run,
            'actions/runs/1/jobs?filter=latest&per_page=100': page,
            'check-runs/33/annotations?per_page=100': [failure],
            'actions/runs/1/artifacts?name=server-release': {'artifacts': [dict(name='server-release', expired=False)]},
        }
        for requested in ['', '1']:
            self.assertEqual(choose(self.repo, requested, responses.__getitem__), run)
        for change in [dict(runner_id=1), dict(runner_name='assigned'), dict(steps=[{'number': 1}]),
                       dict(labels=['windows-latest']), dict(conclusion='timed_out'), dict(status='queued')]:
            page['jobs'][0] = mac | change
            self.assertFalse(eligible(run, self.repo, responses.__getitem__), change)
        page['jobs'][0] = mac
        for conclusion in ['failure', 'skipped', 'cancelled']:
            page['jobs'][1] = required[0] | dict(conclusion=conclusion)
            self.assertFalse(eligible(run, self.repo, responses.__getitem__))
        page['jobs'][1] = required[0] | dict(status='in_progress')
        self.assertFalse(eligible(run, self.repo, responses.__getitem__))
        page['jobs'][1]['completed_at'] = '2026-12-30T12:25:49Z'
        self.assertTrue(eligible(run, self.repo, responses.__getitem__))
        self.assertFalse(eligible(run | dict(status='in_progress'), self.repo, responses.__getitem__))
        page['jobs'][1] = required[0]
        page['total_count'] += 1
        self.assertFalse(eligible(run, self.repo, responses.__getitem__))
        page['total_count'] -= 1
        for evidence in [[], [failure | dict(message='Cancelled by user')],
                         [failure, failure | dict(message='Test failure')]]:
            responses['check-runs/33/annotations?per_page=100'] = evidence
            with self.assertRaises(SystemExit):
                choose(self.repo, '1', responses.__getitem__)

    def test_approval_binds_to_exact_ancestor(self):
        sha = self.run['head_sha']
        head = 'b' * 40
        summary = io.StringIO()
        responses = {'git/ref/heads/main': {'object': {'sha': head}},
                     f'compare/{sha}...{head}?per_page=1': {'status': 'ahead', 'ahead_by': 2}}
        def review(approval):
            return confirm(self.repo, self.run, approval, summary, responses.get)
        for value in ['', head, sha[:8]]:
            with self.assertRaises(SystemExit):
                review(value)
        self.assertIn(f'approve_sha={sha}', summary.getvalue())
        self.assertEqual(review(sha), head)
        responses[f'compare/{sha}...{head}?per_page=1']['status'] = 'diverged'
        with self.assertRaises(SystemExit):
            review(sha)
        responses['git/ref/heads/main']['object']['sha'] = sha
        self.assertEqual(review(''), sha)

    def test_stable_patch_once(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'app').mkdir()
            cargo = root / 'Cargo.toml'
            app = root / 'app/pubspec.yaml'
            cargo.write_text('[workspace.package]\nversion = "1.2.9"\n')
            app.write_text('version: 1.2.9+12\n')
            with self.assertRaises(ValueError):
                advance(root, 'v1.2.9-rc.1')
            self.assertIsNone(advance(root, 'v1.1.0'))
            self.assertEqual(advance(root, 'v1.2.9'), '1.2.10+13')
            self.assertIsNone(advance(root, 'v1.2.9'))
            self.assertEqual(app.read_text(), 'version: 1.2.10+13\n')
            self.assertIn('version = "1.2.10"', cargo.read_text())
            app.write_text('version: 1.2.8+12\n')
            with self.assertRaises(ValueError):
                advance(root, 'v1.2.10')


if __name__ == '__main__':
    unittest.main()
