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

Keep `.env` private and back it up with your data. Start with fresh volumes. Keep `postgres18-data` (PostgreSQL 18.7) and `server-data` (local files and Vault key). The bundled database accepts only private Unix socket connections. Existing SQLite and older PostgreSQL volumes are not automatically migrated. Keep old volumes and backups separate. Never run `docker compose down -v` to upgrade. No execution environment is bundled. Enable **Use this computer** in the desktop app or pair a standalone envd in Settings to grant shell access. See the repository README for external storage and OIDC configuration.

The isolated Chromium service is included by default. To omit it, pass
`-f compose.yaml -f compose.browser-disabled.yaml` to every Compose command.
For a trusted, dedicated external Chrome, set `BROWSER_CDP_URL=http://host:port`
in `.env` and instead use `-f compose.yaml -f compose.browser-external.yaml`.
Keep CDP private. The browser operator can see website and sign-in data.
Changing files does not stop previously running services.

## Storage options

Use the same `-f` options on every Compose command. For S3 with bundled PostgreSQL use `-f compose.yaml -f compose.s3.yaml`. Copy the S3 settings from `.env.example` into your private `.env`. Keep `server-data` for the Vault key.

For external PostgreSQL and S3 use `-f compose.yaml -f compose.external.yaml`. Provision restricted Core, Hub and Vault logins and the Core capsule broker before startup. Set all three URLs as in `.env.example` with `sslmode=verify-full` and `sslrootcert=/run/secrets/pg_root_ca`. Set `PG_SSLROOTCERT_PATH` to the host CA bundle. Supply two independent, persistent raw 32-byte files via `VAULT_KEY_PATH` and `CAPSULE_DB_KEY_PATH`. Compose mounts them read-only and sets `VAULT_KEY_FILE` and `CAPSULE_DB_KEY_FILE` inside core. Do not reuse or regenerate these keys on upgrade.
