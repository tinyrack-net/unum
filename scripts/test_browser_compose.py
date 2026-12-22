"""Render isolated Compose models without a daemon, an operator .env or containers."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import unittest


DEPLOY = Path(__file__).resolve().parents[1] / "deploy"
EXTERNAL = "compose.browser-external.yaml"
DISABLED = "compose.browser-disabled.yaml"


def config(*overlays, profiles=False, **env):
    cmd = ["docker", "compose", "--env-file", os.devnull, "-f", "compose.yaml"]
    for overlay in overlays:
        cmd.extend(["-f", overlay])
    if profiles:
        cmd.extend(["--profile", "*"])
    return subprocess.run(
        cmd + ["config", "--format", "json"],
        cwd=DEPLOY,
        env={
            "PATH": os.environ["PATH"],
            "HOME": str(Path.home()),
            "ENV_FILE": os.devnull,
            "HUB_INITIAL_TOKEN": "fixture",
            **env,
        },
        text=True,
        capture_output=True,
    )


class BrowserCompose(unittest.TestCase):
    def services(self, *overlays, **env):
        rendered = config(*overlays, **env)
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        services = json.loads(rendered.stdout)["services"]
        for name, service in services.items():
            if name != "core":
                self.assertFalse(service.get("ports"), name)
            if name not in ("core", "browser"):
                self.assertNotIn("cdp", service["networks"])
        self.assertEqual([p["target"] for p in services["core"]["ports"]], [7000])
        return services

    def test_default_is_private_and_does_not_gate_core(self):
        services = self.services()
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

    def test_disabled_clears_stale_url(self):
        services = self.services(DISABLED, profiles=True, BROWSER_CDP_URL="http://old:9222")
        self.assertEqual(set(services), {"core", "sandbox", "postgres"})
        env = services["core"]["environment"]
        self.assertEqual(env["BROWSER_BACKEND"], "disabled")
        self.assertEqual(env["BROWSER_CDP_URL"], "")

    def test_external_requires_url(self):
        result = config(EXTERNAL)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BROWSER_CDP_URL", result.stderr)

    def test_external_with_external_storage(self):
        url = "http://chromium.internal:9333"
        services = self.services(
            "compose.external.yaml", EXTERNAL,
            BROWSER_CDP_URL=url,
            DATABASE_URL="postgres://db/core",
            HUB_DATABASE_URL="postgres://db/hub",
            VAULT_DATABASE_URL="postgres://db/vault",
            VAULT_KEY_PATH="/fixture/key",
            CORE_FILES_S3_BUCKET="fixture",
            AWS_REGION="us-east-1",
        )
        self.assertEqual(set(services), {"core", "sandbox"})
        env = services["core"]["environment"]
        self.assertEqual(env["BROWSER_BACKEND"], "cdp")
        self.assertEqual(env["BROWSER_CDP_URL"], url)

    def test_targeted_integration_stack_still_includes_browser(self):
        services = self.services("compose.test.yaml", NET="10.241.3")
        dependency = services["core"]["depends_on"]["browser"]
        self.assertEqual(dependency["condition"], "service_started")


if __name__ == "__main__":
    unittest.main()
