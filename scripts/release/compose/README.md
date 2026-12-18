# Unum on Linux (AMD64 or ARM64)

Use Docker Compose v2 and OpenSSL. Chromium requires unprivileged user namespaces and a compatible seccomp profile (default `/usr/share/containers/seccomp.json`, from containers-common). If needed, set `BROWSER_SECCOMP_PROFILE` in `.env`. Do not disable Chromium sandboxing.

From the extracted `unum-compose` directory, on first install only:

```sh
sh init.sh
docker compose config --quiet
docker compose up -d
docker compose logs core | grep 'setup code'
```

Open http://localhost:7000 and enter the setup code. The server port binds to loopback by default. For remote access, use HTTPS with WebSocket forwarding to core. Do not expose the browser or vault.

Keep `.env` private and back it up with your data. The default uses SQLite and named volumes. Before upgrading, back up the data, review changes to `.env.example`, and retain the same `.env` and Compose project name. Stop and remove old env-hub, browser-hub and vault containers before starting the unified server. Existing envd clients should connect to port 7000, not 7100. Never run `docker compose down -v` to upgrade. The bundled sandbox is an operator-managed environment: plan its update separately and preserve its workspace and pairing token. See the repository README for external storage and OIDC configuration.
