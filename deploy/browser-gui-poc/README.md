# Standalone Chromium viewer (local experiment)

Run from this directory on Linux with Docker Compose. This is a separate test fixture, not a service in the AGENT stack. It has no agent, CDP endpoint, Vault, per-user isolation, or control handoff. Use only the bundled test page; do not enter real credentials or expose it to a network.

The host needs unprivileged user namespaces and an installed containers/common seccomp profile allowing them (`/usr/share/containers/seccomp.json`, or set `BROWSER_SECCOMP_PROFILE` to a compatible absolute path). The app fails closed if the namespace check fails. Don't disable the browser sandbox.

```sh
docker compose up -d --build
# Once the viewer has started, display its temporary password locally:
docker compose exec -T viewer head -1 /run/viewer-password
```

Visit https://127.0.0.1:7090/ as `preview`. The local viewer uses a self-signed certificate. To check the certificate fingerprint before accepting it:

```sh
docker compose exec -T viewer openssl x509 -in /config/certs/web-fullchain.pem -noout -fingerprint -sha256
```

Enter `Hello AGENT 7090` and click the button. The result turns green when the text matches. Touch clients default to scaling the full desktop; landscape is easier to read. Closing the viewer does not close Chromium. Anyone with viewer access shares the same desktop.

For an automated check on a freshly started, unused instance with uv and Playwright Chromium installed:

```sh
uv run check.py /tmp/agent-gui
```

The check drives only the outer viewer. It checks the login redirect, unauthenticated WebSocket rejection, typed text and click through the canvas, then reconnects at phone sizes. Screenshots are saved to the specified directory. Do not run during manual use.

```sh
docker compose down -v
```

The profile and configuration use tmpfs. The password is regenerated on startup. Removing the container also discards its writable layer. No AGENT volumes are used.
