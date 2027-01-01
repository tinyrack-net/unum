"""Offline release bundle regressions. No image resolution, daemon or cluster required."""
import os
from pathlib import Path
import re
import shutil
import tempfile
import unittest

if __package__:
    from .release import package
else:
    from release import package


class Packaging(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix='unum-packaging-')).resolve()
        cls.images = {name: f'example.invalid/unum-{name}@sha256:{digit * 64}'
                      for name, digit in [('server', '1'), ('browser', '2')]}
        package.render(cls.root, cls.images)
        cls.compose = cls.root / 'compose'
        cls.kube = cls.root / 'kubernetes'

    def test_bootstrap(self):
        for directory in (self.compose, self.kube):
            self.assertFalse(list(directory.rglob('*broker*')))
            for file in directory.rglob('*.yaml'):
                self.assertNotRegex(file.read_text(), r'broker|CAPSULE_DB_KEY|(?:HUB|VAULT)_DATABASE_URL')
        for path in ('compose-pg/pg_hba.conf', 'compose-pg/pg_ident.conf', 'postgres-init.sql',
                     'compose.s3.yaml', 'compose.external.yaml', 'compose.external-local.yaml',
                     'compose.pg-ca.yaml', 'security/seccomp.json'):
            self.assertEqual((self.compose / path).read_bytes(), (package.DEPLOY / path).read_bytes())
        source = (self.compose / 'compose.yaml').read_text()
        self.assertNotIn('../', source)
        sql = (self.compose / 'postgres-init.sql').read_text()
        self.assertEqual(sql.count('CREATE ROLE'), 1)
        self.assertEqual(sql.count('CREATE DATABASE'), 1)
        self.assertIn('CREATE DATABASE core OWNER core;', sql)
        self.assertIn('CREATE ROLE core LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE '
                      'NOREPLICATION NOBYPASSRLS;', sql)
        self.assertNotIn('broker', sql)
        ident = (self.compose / 'compose-pg/pg_ident.conf').read_text()
        self.assertEqual([line.split() for line in ident.splitlines() if not line.startswith('#')],
                         [['unum', 'unum_server', 'core']])

    def test_instructions(self):
        compose = (self.compose / 'README.md').read_text(encoding='utf-8')
        template = (self.compose / '.env.example').read_text()
        kube = (self.kube / 'README.md').read_text(encoding='utf-8')
        for text in (compose, template, kube):
            self.assertNotIn('deploy/', text)
            self.assertNotIn('crates/', text)
        for text in (compose, kube):
            self.assertNotRegex(text, r'broker|CAPSULE_DB_KEY|(?:HUB|VAULT)_DATABASE_URL')
            self.assertIn('DATABASE_URL', text)
            self.assertIn('migrations', text)
        self.assertIn('-f compose.yaml -f compose.s3.yaml', compose)
        self.assertIn('compose.s3.yaml', template)
        self.assertIn('UNUM_BIND=127.0.0.1', template)
        self.assertNotIn('DEV-SETUP', template)
        self.assertNotIn('Build the Compose images', kube)
        for path in ('.', 'overlays/pvc'):
            self.assertIn(f'kubectl --context offline kustomize {path}', kube.splitlines())

    def test_kubernetes_browser_profile(self):
        for name in ('LICENSE', 'README.md', 'seccomp.json'):
            self.assertEqual((self.kube / 'security' / name).read_bytes(),
                             (package.DEPLOY / 'security' / name).read_bytes())
        start = (package.DEPLOY / 'browser/start.sh').read_text()
        self.assertIn('Xvfb -displayfd', start)
        self.assertNotIn('--no-sandbox', start)
        self.assertNotIn('export DISPLAY=:99', start)

    def test_kubernetes_tree(self):
        for path in ('kustomization.yaml', 'base/kustomization.yaml', 'base/core.yaml',
                     'base/browser.yaml', 'overlays/pvc/kustomization.yaml',
                     'overlays/pvc/core-storage.yaml', 'overlays/pvc/objects.yaml'):
            self.assertTrue((self.kube / path).is_file(), path)
        for name, file in [('server', 'core.yaml'), ('browser', 'browser.yaml')]:
            self.assertIn('image: ' + self.images[name], (self.kube / 'base' / file).read_text())

    @unittest.skipUnless(shutil.which('kubectl'), 'requires kubectl')
    def test_kustomize(self):
        for path in ('.', 'base', 'overlays/pvc'):
            with self.subTest(path=path):
                yaml = package.kustomize(self.kube / path)
                refs = re.findall(r'^\s*(?:- )?image: (\S+)', yaml, re.M)
                self.assertCountEqual(refs, self.images.values())
                pvc = path == 'overlays/pvc'
                self.assertEqual('CORE_FILES_S3_BUCKET' in yaml, not pvc)
                for marker in ('kind: PersistentVolumeClaim', 'claimName: core-objects',
                               'mountPath: /data/objects'):
                    self.assertEqual(marker in yaml, pvc, marker)
                self.assertIn('name: DATABASE_URL', yaml)
                self.assertIn('mountPath: /run/keys', yaml)
                self.assertIn('name: VAULT_KEY_FILE', yaml)
                self.assertNotRegex(yaml, 'capsule-db|postgres-ca|unum-hub|unum-vault')

    @unittest.skipIf(os.environ.get('UNUM_LOCAL_DISCOVERY') == '1', 'requires Compose CLI')
    def test_compose_config(self):
        shutil.copyfile(self.compose / '.env.example', self.compose / '.env')
        context = 'desktop-linux' if os.name == 'nt' else 'default'
        for s3 in (False, True):
            with self.subTest(s3=s3):
                services = package.compose_services(self.compose, s3=s3, context=context)
                self.assertEqual({k: v['image'] for k, v in services.items()}, {
                    'postgres': 'postgres:18.7', 'core': self.images['server'],
                    'browser': self.images['browser'],
                })
                self.assertFalse(any('build' in v for v in services.values()))
                env = services['core']['environment']
                self.assertEqual(env.get('CORE_FILES_S3_BUCKET'), 'offline-bucket' if s3 else None)
                self.assertIn('host=/var/run/postgresql', env['DATABASE_URL'])
                mounts = {v['target']: v for v in services['postgres']['volumes']}
                for target, source in [('/etc/unum-pg', 'compose-pg'),
                                       ('/docker-entrypoint-initdb.d/init.sql', 'postgres-init.sql')]:
                    self.assertTrue(mounts[target]['read_only'])
                    self.assertEqual(Path(mounts[target]['source']), self.compose / source)


if __name__ == '__main__':
    unittest.main()
