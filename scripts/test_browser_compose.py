"""Render isolated Compose models without a daemon, an operator .env or containers."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


DEPLOY = Path(__file__).resolve().parents[1] / "deploy"
EXTERNAL = "compose.browser-external.yaml"
DISABLED = "compose.browser-disabled.yaml"


def config(*overlays, profiles=False, **env):
    with tempfile.TemporaryDirectory() as tmp:
        empty = Path(tmp).resolve() / 'empty.env'
        empty.touch()
        cmd = ['docker', 'compose', '--env-file', str(empty), '-f', 'compose.yaml']
        for overlay in overlays:
            cmd.extend(['-f', overlay])
        if profiles:
            cmd.extend(['--profile', '*'])
        # Docker Desktop discovers CLI plugins through the platform's install roots.
        allowed = {'PATH', 'SYSTEMROOT', 'USERPROFILE', 'TEMP', 'TMP', 'PROGRAMFILES', 'PROGRAMDATA',
                   'APPDATA', 'LOCALAPPDATA', 'WINDIR', 'COMSPEC', 'PATHEXT', 'HOMEDRIVE', 'HOMEPATH'}
        host = {k: v for k, v in os.environ.items() if k in allowed}
        host.update(HOME=str(Path.home()), ENV_FILE=str(empty))
        return subprocess.run(cmd + ['config', '--format', 'json'], cwd=DEPLOY,
                              env={**host, **env}, encoding='utf-8', capture_output=True)


@unittest.skipIf(os.environ.get("UNUM_LOCAL_DISCOVERY") == "1", "requires Docker Compose CLI")
class BrowserCompose(unittest.TestCase):
    def services(self, *overlays, **env):
        rendered = config(*overlays, **env)
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        services = json.loads(rendered.stdout)["services"]
        for name, service in services.items():
            if name != "core":
                self.assertFalse(service.get("ports"), name)
            if name not in ("core", "browser"):
                self.assertNotIn("cdp", service.get("networks", {}))
        self.assertEqual([p["target"] for p in services["core"]["ports"]], [7000])
        return services

    def test_fixture_image_build_is_opt_in_and_isolated(self):
        services = self.services('compose.envd-test.yaml', UNUM_IMAGE_TAG='verify-local')
        fixture = services['test-envd']
        self.assertEqual(fixture['build']['target'], 'test-envd')
        self.assertEqual(fixture['image'], 'unum-test-envd:verify-local')
        self.assertFalse(fixture.get('volumes'))
        self.assertFalse(fixture.get('privileged'))
        self.assertNotIn('test-envd', services['core'].get('depends_on', {}))

    def test_module_is_only_a_build_target(self):
        services = self.services('compose.module-test.yaml', UNUM_IMAGE_TAG='verify-local')
        fixture = services['test-module']
        self.assertEqual(fixture['build']['target'], 'test-module')
        self.assertEqual(fixture['image'], 'unum-test-module:verify-local')
        self.assertFalse(fixture.get('volumes'))
        self.assertFalse(fixture.get('privileged'))
        self.assertNotIn('test-module', services['core'].get('depends_on', {}))

    def test_default_is_private_and_does_not_gate_core(self):
        services = self.services()
        self.assertEqual(set(services), {"core", "browser", "postgres"})
        core, browser = services["core"], services["browser"]
        self.assertNotIn("browser", core.get("depends_on", {}))
        self.assertEqual(core["environment"]["BROWSER_BACKEND"], "cdp")
        self.assertEqual(core["environment"]["BROWSER_CDP_URL"], "http://browser:9222")
        self.assertIn("cdp", core["networks"])
        self.assertEqual(set(browser["networks"]), {"cdp"})
        self.assertIn("healthcheck", browser)
        self.assertTrue(browser["read_only"])
        self.assertFalse(browser.get("privileged"))
        self.assertEqual(browser["cap_drop"], ["ALL"])
        self.assertEqual(browser["cap_add"], ["SYS_CHROOT"])
        self.assertCountEqual(
            browser["security_opt"],
            ["no-new-privileges:true", "seccomp=./security/seccomp.json"],
        )
        profile = (DEPLOY / "security/seccomp.json").read_bytes()
        self.assertEqual(json.loads(profile)["defaultAction"], "SCMP_ACT_ERRNO")
        self.assertEqual(
            hashlib.sha256(profile).hexdigest(),
            "886ae167646b7e5db381ecf7c31e6de720a8e8da15cf3202fe1f67f424af2b75",
        )

    def test_private_postgres_and_single_owner(self):
        services = self.services()
        core, pg = services['core'], services['postgres']
        self.assertEqual(pg['image'], 'postgres:18.7')
        self.assertEqual(pg['network_mode'], 'none')
        self.assertIn('listen_addresses=', pg['command'])
        self.assertEqual(core['depends_on']['postgres']['condition'], 'service_healthy')
        env = core['environment']
        socket = '/var/run/postgresql'
        self.assertNotIn('CAPSULE_DB_KEY_FILE', env)
        self.assertEqual({k for k in env if k.endswith('DATABASE_URL')}, {'DATABASE_URL'})
        self.assertEqual(env['DATABASE_URL'], f'postgres://core@localhost/core?host={socket}&sslmode=disable')
        self.assertNotIn('POSTGRES_PASSWORD', env)
        mounts = {v['target']: v for v in core['volumes']}
        self.assertEqual(set(mounts), {'/data', socket})
        self.assertTrue(mounts[socket]['read_only'])
        pg_mounts = {v['target']: v for v in pg['volumes']}
        self.assertEqual(pg_mounts[socket]['source'], mounts[socket]['source'])
        self.assertIn('/var/lib/postgresql', pg_mounts)
        self.assertTrue(pg_mounts['/docker-entrypoint-initdb.d/init.sql']['read_only'])

    def test_disabled_clears_stale_url(self):
        services = self.services(DISABLED, profiles=True, BROWSER_CDP_URL="http://old:9222")
        self.assertEqual(set(services), {"core", "postgres"})
        env = services["core"]["environment"]
        self.assertEqual(env["BROWSER_BACKEND"], "disabled")
        self.assertEqual(env["BROWSER_CDP_URL"], "")

    def test_external_requires_url(self):
        result = config(EXTERNAL)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BROWSER_CDP_URL", result.stderr)

    def test_s3_keeps_private_postgres_and_vault_volume(self):
        services = self.services('compose.s3.yaml', DISABLED, CORE_FILES_S3_BUCKET='fixture',
                                 AWS_REGION='us-east-1', AWS_ENDPOINT='https://s3.example.org')
        self.assertEqual(set(services), {'core', 'postgres'})
        core = services['core']
        env = core['environment']
        self.assertEqual(env['CORE_FILES_S3_BUCKET'], 'fixture')
        self.assertEqual(env['AWS_REGION'], 'us-east-1')
        self.assertEqual(env['AWS_ENDPOINT'], 'https://s3.example.org')
        self.assertNotIn('CAPSULE_DB_KEY_FILE', env)
        self.assertIn('host=/var/run/postgresql', env['DATABASE_URL'])
        self.assertEqual(core['depends_on']['postgres']['condition'], 'service_healthy')
        self.assertEqual({v['target'] for v in core['volumes']}, {'/data', '/var/run/postgresql'})

    def test_external_with_external_storage(self):
        url = "http://chromium.internal:9333"
        database = 'postgres://owner@db/unum?sslmode=verify-full'
        services = self.services(
            "compose.external.yaml", EXTERNAL, DATABASE_URL=database,
            BROWSER_CDP_URL=url,
            VAULT_KEY_PATH="/fixture/key",
            CORE_FILES_S3_BUCKET="fixture",
            AWS_REGION="us-east-1",
        )
        self.assertEqual(set(services), {"core"})
        env = services["core"]["environment"]
        self.assertEqual(env["BROWSER_BACKEND"], "cdp")
        self.assertEqual(env["BROWSER_CDP_URL"], url)
        self.assertEqual(env['CORE_FILES_S3_BUCKET'], 'fixture')
        self.assertFalse(services['core'].get('depends_on'))
        self.assertFalse(services['core'].get('volumes'))
        self.assertEqual({k for k in env if k.endswith('DATABASE_URL')}, {'DATABASE_URL'})
        self.assertEqual(env['DATABASE_URL'], database)
        self.assertEqual(env['VAULT_KEY_FILE'], '/run/secrets/vault_key')
        self.assertEqual([v['source'] for v in services['core']['secrets']], ['vault_key'])

    def test_external_local_without_tls_or_ca(self):
        database = 'postgres://owner@db/app?sslmode=disable'
        services = self.services('compose.external-local.yaml', DISABLED,
                                 DATABASE_URL=database, VAULT_KEY_PATH='/fixture/key')
        self.assertEqual(set(services), {'core'})
        core = services['core']
        self.assertFalse(core.get('depends_on'))
        self.assertEqual([v['target'] for v in core['volumes']], ['/data'])
        self.assertNotIn('CORE_FILES_S3_BUCKET', core['environment'])
        self.assertEqual(core['environment']['DATABASE_URL'], database)
        self.assertEqual([v['source'] for v in core['secrets']], ['vault_key'])

    def test_optional_private_ca_keeps_vault_key(self):
        database = 'postgres://owner@db/app?sslmode=verify-full&sslrootcert=/run/secrets/pg_root_ca'
        services = self.services('compose.external.yaml', 'compose.pg-ca.yaml',
                                 DATABASE_URL=database, VAULT_KEY_PATH='/fixture/key',
                                 PG_SSLROOTCERT_PATH='/fixture/ca.pem',
                                 CORE_FILES_S3_BUCKET='fixture', AWS_REGION='us-east-1')
        self.assertEqual(set(services), {'core', 'browser'})
        self.assertEqual(services['core']['environment']['DATABASE_URL'], database)
        self.assertEqual({v['source'] for v in services['core']['secrets']},
                         {'vault_key', 'pg_root_ca'})

    def test_integration_without_cdp_has_no_browser_dependency(self):
        services = self.services('compose.test.yaml', 'compose.no-cdp-test.yaml', DISABLED,
                                 NET='10.241.3', BROWSER_CDP_URL='http://old:9222')
        self.assertEqual(set(services), {'core', 'postgres'})
        core = services['core']
        self.assertEqual(set(core['depends_on']), {'postgres'})
        self.assertEqual(core['depends_on']['postgres']['condition'], 'service_healthy')
        self.assertEqual(core['environment']['BROWSER_BACKEND'], 'disabled')
        self.assertEqual(core['environment']['BROWSER_CDP_URL'], '')
        self.assertIn('host.docker.internal', str(core['extra_hosts']))

    def test_targeted_integration_stack_still_includes_browser(self):
        services = self.services("compose.test.yaml", NET="10.241.3")
        dependency = services["core"]["depends_on"]["browser"]
        self.assertEqual(dependency["condition"], "service_started")


if __name__ == "__main__":
    unittest.main()
