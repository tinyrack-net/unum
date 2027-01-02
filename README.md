# Unum

A personal AI assistant with a Flutter client and one Rust server. The server
hosts the web app; desktop and mobile connect to the same URL. JavaScript runs
in disposable workers. Shell and local files require explicit environment pairing.

**Existing installations:** do not start this build on pre-baseline data.
Review the [offline transition](https://github.com/tinyrack-net/unum/blob/e02b90f1f8bfdf73e56f8b78edb3013e573e95e9/tools/rebaseline/README.md) on an isolated restore
before approving a cutover. Use matching app and server protocols.

## Install

For Linux AMD64 or ARM64, download the Compose or Kubernetes archive and
`SHA256SUMS` from the [GitHub release](https://github.com/tinyrack-net/unum/releases).
Run `sha256sum --check --ignore-missing SHA256SUMS` in the download directory.
Confirm that the selected archive is listed as `OK`, then extract it and
follow the included README.
The server and browser images are pinned to multi-platform GHCR digests.
For a first Compose installation, run `sh init.sh` inside `unum-compose`.
The release bundle binds to loopback by default. Keep its private `.env`
across upgrades. Never set a fixed setup code in production.

### Compose from source

Use Docker Compose 2.24.4+ on Linux. For a new installation only, copy
`deploy/.env.example` to `deploy/.env`. Unlike the release bundle, the source
example binds to all interfaces. Set `UNUM_BIND=127.0.0.1` in `deploy/.env`
for local access before starting the stack. From the repository root:

```sh
docker compose -f deploy/compose.yaml build
docker compose -f deploy/compose.yaml up -d
docker compose -f deploy/compose.yaml logs core | grep 'setup code'
```

Open `http://localhost:7000` on the host. Core serves the Flutter web client.
For password setup, enter the setup code and register the administrator.
Connect a model now or choose **Set up later** and configure a default model
under **Settings → Language model**. For remote clients, expose only Core
via private HTTPS with WebSocket forwarding. Enter that server URL in the
mobile or desktop app and sign in. Each device has a separate revocable session.
Shell access requires [explicit environment pairing](#environments).

### Storage options

For deployments predating the baseline, review the [offline transition checks](https://github.com/tinyrack-net/unum/blob/e02b90f1f8bfdf73e56f8b78edb3013e573e95e9/tools/rebaseline/README.md) and rehearse on an isolated copy first.

Run one server replica. The default Compose stack includes PostgreSQL 18.7
without a profile. It accepts peer-authenticated connections over a private
Unix socket only. On first initialization it creates database `core` owned by
ordinary role `core`. The server never needs PostgreSQL administrator credentials.
Keep both `postgres18-data` (database cluster) and `server-data` (local objects
and Vault key). The startup migrations do not import SQLite or merge older
multi-database deployments. For a new installation use fresh volumes and keep
previous data and backups separate.

For Compose, add one of these overlays after `-f deploy/compose.yaml` on
**every** command. Switching storage does not copy data.

* `-f deploy/compose.s3.yaml` moves object storage to an existing S3 bucket.
  Configure the bucket, region, AWS credentials and optional endpoint as in
  [the example](deploy/.env.example). Keep both volumes for PostgreSQL and
  the Vault key.
* `-f deploy/compose.external.yaml` uses external PostgreSQL and the same S3
  settings with a read-only server filesystem and no server data volumes.
* `-f deploy/compose.external-local.yaml` uses external PostgreSQL and keeps
  objects on `server-data`.

For either external option set `DATABASE_URL` to the URL of a dedicated database
with URL-encoded credentials for its ordinary owner. No superuser, role creation,
database creation, extension installation or separate migration step is needed for new installations.
The PostgreSQL driver handles TLS according to the URL. Prefer `sslmode=verify-full`
for network connections. To use a private CA with Compose, add `-f deploy/compose.pg-ca.yaml`,
set `PG_SSLROOTCERT_PATH` to the host file and include `sslrootcert=/run/secrets/pg_root_ca`
in the URL. Set `VAULT_KEY_PATH` to a persistent file of exactly 32 raw random bytes
(not hex or base64). Compose mounts it read-only and sets `VAULT_KEY_FILE`.

[Kubernetes](deploy/kubernetes/README.md) uses external PostgreSQL. The default
uses S3 without a PVC; `overlays/pvc` replaces only object storage with the
`core-objects` claim. Both take `DATABASE_URL` and the Vault key from Secrets.
Use the Kubernetes mount paths, not the Compose paths.

### Backup and restart

Stop server writes for a consistent backup. Preserve the whole database,
including all three schemas and their migration histories, and all objects
(local volume, PVC or entire bucket, including `unum/` prefixes). Back up the
original Vault key and deployment secrets separately. Never regenerate the key
for existing data. Restore matching data and key together, start one server
and check sign-in, a known file, Vault decryption, capsule access and pairings.
This does not back up files on connected computers.

On restart, unfinished turns are marked interrupted and pending approvals
cancelled. Inspect side effects before resubmitting; no action is replayed.

## Private accounts for trusted users only

**Do not offer this as a public service.** Use a private network and HTTPS.
All users must be trusted. Processes, network access, computing resources and
browser infrastructure are shared. No per-user quotas or hostile-tenant
security boundary are provided. An administrator can issue a reset code and
therefore must be trusted with account recovery. Never give users shell access
to the server host, its database, or other users' environment directories.

* Setup creates the first administrator. Password sign-in requires an email
  address (ASCII, case-insensitive) and password. Email is an identifier, not
  proof of mailbox ownership. No public signup or outbound mail is required.
* Settings → Administrator → User management is available only to administrators. They can
  create local accounts (password or mixed mode), rename, change roles,
  disable or reactivate other accounts, sign out
  sessions, or issue a single-use password reset code (expires in 15 minutes).
  Reset and password-change actions require an existing local password.
  OIDC-only accounts cannot acquire a password through recovery. The directory
  reports `has_password` and `has_oidc` independently of the current session.
  Share codes privately. Role/status changes revoke sessions. No account
  deletion, impersonation endpoint, shared projects or shared API providers.
* Each account configures its own model/API connections, Vault, projects,
  files, environments, MCP servers, browser state, notes, skills, capsules and
  schedules. Global means within the signed-in account. New users have no
  environment; install and pair envd yourself if you want shell access.
* On a fresh server with OIDC enabled (`mixed` or `oidc`), sign in with OIDC
  and enter the server setup code. The first person to finish both steps gets
  the administrator account. The verified email and optional name come from
  the ID token; no subject configuration, email entry or password is required.
  A login alone does not claim the server. In password mode, enter the setup
  code and register directly with email and password. Existing servers never
  reopen signup for administrators.
  Never switch a password-only installation to OIDC-only without a linked admin.
  In mixed or OIDC mode, `CORE_OIDC_AUTO_SIGNUP=true` allows a new subject
  to create a **User** at first sign-in after setup. Default: `false`.
  Restrict application access at the IdP to trusted users before enabling it.
  The provider must return `email` and boolean `email_verified: true` in the
  signed ID token. Unum requests `email` and `profile`; `name` is optional.
  Existing emails never link accounts. Later sign-ins use issuer + subject,
  not the email claim, and do not overwrite local profiles or roles. Turning
  signup off does not revoke existing accounts. Disable a user in Unum for
  immediate session revocation; IdP changes alone do not end active sessions.
  OIDC-only mode rejects password sign-in and recovery.

## Environments

Every installation starts without an execution environment. Chat, the JavaScript
runtime, remote MCP services and the browser do not require one. Connect a
computer for shell access, local files, projects or environment-hosted MCP.

### Use this computer

In desktop releases, **Use this computer** is off until you opt in locally
at sign-in or in Settings → This device. While signed in and running (including
in the tray), the app allows file changes in every folder accessible to your OS
account and command execution as that account. Turning it off stops the local
daemon and keeps its pairing. The choice is separate for each server.

### Connect another computer or server

1. Install the [standalone envd](#standalone-envd-and-desktop-reuse) on the target.
2. Register an environment in **Settings → Environments**. Use the issued name
   and one-time display of the pairing token to configure envd locally.
3. Set `ENVD_HUB_URL` (use `wss://` for a remote server), `ENVD_NAME` and
   `ENVD_TOKEN` in the process environment and start `envd`. Check that the
   environment shows as connected before choosing a project folder.

Stop standalone envd to withdraw access locally. Unlinking revokes the pairing,
not the process. You own provisioning, isolation, restarts, backups, resets and
removal. No environment lifecycle or snapshot tools are available.

### Standalone envd and desktop reuse

The release contains `envd-<version>-<os>-<arch>` for Linux and Windows
(`amd64` and `arm64`) and Apple Silicon Macs (`darwin-arm64` only).
Verify the checksum,
extract the `.tar.gz` or Windows `.zip`, and run `envd --help`. The standalone
binaries are not yet code-signed or notarized. Pair only with your own server
and only when you intend to grant full shell access as the current OS user.

Desktop CI packages the matching envd artifact with each native client.

## Development

Use Python 3.11+, Git and the SDKs for the affected targets. Start from the repository root:

```sh
python scripts/verify.py test --plan --why
python scripts/verify.py test --iterate
python scripts/verify.py test
```

Inspect `python scripts/verify.py test --help` for named targets and integration profiles.
A plan, focused repeat or deferred target is not final coverage. See the
[screen capture guide](scripts/ui/README.md) for browser and widget checks.
If SwiftPM stalls downloading PDFium, run `flutter pub get --enforce-lockfile` in `app/`,
then `python3 scripts/apple_packages.py macos` (or `ios`) from the root before building.

Generate the app status contract with `cargo test -p unum-proto generate_status -- --ignored`.

Run database tests on Linux with a private PostgreSQL 18 installation, never a deployment URL:

```sh
python3 tools/pg-capsule-fixture/workspace.py --root <pg18-usr> -- cargo test --locked --workspace
```

Core, Hub and Vault own separate SQLx histories in `public`, `unum_hub` and
`unum_vault`. Append numbered migrations in the owning crate. Never edit a released SQL file.
Test fresh setup, upgrade, restart and `python scripts/verify.py test --profile external` for storage changes.

## Releases

A push to main can publish preview images. Preparing a draft and publishing a
release are separate actions. Publication triggers downstream builds and may
roll out to live servers. Review the exact revision, checksums, client protocol,
backup and recovery plan before publication. Never replace a published binary.
See [workflows](.github/workflows) and [release tooling](scripts/release).
