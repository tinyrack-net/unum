# Server browser in Compose

With Docker Compose 2.24.4+ the base stack includes non-root Chromium on Xvfb.
Only `core` and `browser` share the CDP network. No CDP port is published.
Core starts independently of browser health. The host must allow Linux user
namespaces; the [bundled seccomp profile](../security/README.md) is resolved
relative to the Compose project directory. If host policy prevents sandboxed
Chromium, use one of the alternatives below instead of disabling security checks.
Restrict browser egress to public sites with firewall policy.

From `deploy/` with a configured `.env`, select **one** configuration. These
commands only validate it; use the same `-f` arguments for `build`, `up` and
other operations. You can also include `-f compose.external.yaml` for external
storage or `-f compose.oidc.yaml` for OIDC before the browser override.

```sh
# Default: BROWSER_BACKEND=cdp, BROWSER_CDP_URL=http://browser:9222
docker compose -f compose.yaml config --quiet

# No server browser: BROWSER_BACKEND=disabled
docker compose -f compose.yaml -f compose.browser-disabled.yaml config --quiet

# Operator-managed CDP: BROWSER_BACKEND=cdp; set BROWSER_CDP_URL in .env
# to a private http://host:port reachable from the core container.
docker compose -f compose.yaml -f compose.browser-external.yaml config --quiet
```

Both overrides remove the `browser` service rather than leaving it available
under a profile. Changing `.env` alone does not remove it. If switching an
existing installation, stop the old browser separately with the original
configuration; omitting it does not stop a running container.

CDP permits unauthenticated control of the browser. Use a dedicated, sandboxed
Chromium instance, not a personal profile. Allow access only from `core`, never
from user environments, the LAN or the Internet. `localhost` in the URL means the core
container, not the Docker host. Unum does not start or manage external Chromium.
