# Unum on Linux (AMD64 or ARM64)

**Private deployments for trusted users only. Do not expose as a public service.**

Use Docker Compose v2.24.4+. Chromium requires unprivileged user namespaces and a compatible seccomp profile (bundled `./security/seccomp.json`). If needed, set `BROWSER_SECCOMP_PROFILE` in `.env`. Do not disable Chromium sandboxing.

From the extracted `unum-compose` directory, on first install only:

```sh
sh init.sh
docker compose config --quiet
docker compose up -d
docker compose logs core | grep 'setup code'
```

Open http://localhost:7000 and enter the setup code. The server port binds to loopback by default. For remote access, use HTTPS with WebSocket forwarding to core. Do not expose the browser.

Keep `.env` private and back it up with your data. Use a fresh server-data volume. The unified server stores SQLite databases, files and the Vault key there. It does not migrate settings from earlier releases. Keep old volumes and backups separate. Never run `docker compose down -v` to upgrade. No execution environment is bundled. Enable **Use this computer** in the desktop app or pair a standalone envd in Settings to grant shell access. See the repository README for external storage and OIDC configuration.

The isolated Chromium service is included by default. To omit it, pass
`-f compose.yaml -f compose.browser-disabled.yaml` to every Compose command.
For a trusted, dedicated external Chrome, set `BROWSER_CDP_URL=http://host:port`
in `.env` and instead use `-f compose.yaml -f compose.browser-external.yaml`.
Keep CDP private. The browser operator can see website and sign-in data.
Changing files does not stop previously running services.
