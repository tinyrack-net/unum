# Trusted-user Kubernetes deployment

Build the Compose images and use Kustomize `images` to point at your own registry or load both images (`unum-server`, `unum-browser`) into your cluster.

Use a dedicated namespace with a NetworkPolicy-capable CNI. **Private deployments for trusted users only. Do not expose as a public service.** Run one server replica with the Recreate strategy. No Docker socket, operator or Kubernetes API access is required.

## Choose object storage

Render **one** variant from this directory. Both use external PostgreSQL; neither deploys a database. The default uses an existing S3 bucket and no PVC. The overlay replaces only S3 with the `core-objects` ReadWriteOnce claim (10 GiB, default StorageClass). Adjust capacity and StorageClass before use. The volume must support writes by UID/GID 65532 at `/data/objects`. The rest of the server root filesystem stays read-only. Changing variants does not migrate objects.

```sh
kubectl --context offline kustomize .
kubectl --context offline kustomize overlays/pvc
```

## PostgreSQL bootstrap

1. Have the DBA provision a dedicated PostgreSQL 18.7 cluster. Create three DBA-owned databases `core`, `hub`, `vault`, each with its own same-named LOGIN role. Use NOINHERIT and no superuser, database creation, role creation, replication or RLS bypass privileges. Revoke PUBLIC database access (including unrelated databases) and PUBLIC privileges on each public schema. Grant each login CONNECT and public schema USAGE, CREATE only in its own database. Core also needs CREATE and TEMP on its database and the `pg_trgm` extension available.
2. Before first startup the **DBA**, not the application, installs `broker.sql` once in `core` using a privileged connection with stop-on-error. Use the bundled file or `crates/core/src/runtime/pg_store/broker.sql` from the matching source revision. Do not grant `core` ownership of the broker, membership in `unum_role_admin` or CREATE on `unum_broker`. Allow generated capsule logins to reach `core` over TLS with SCRAM authentication; do not force connections through a shared login.
3. The server runs its own migrations, including `0067_capsule_stores.sql`, automatically. Do not apply 0067 manually.

## Required Secrets

Provision these in the same namespace via your secret manager. Never commit credentials. Use nonempty values and a PostgreSQL DNS name matching the server certificate. Include the following query in the Core `DATABASE_URL` itself (not just a client environment variable), and use the same TLS settings for Hub and Vault:

```text
?sslmode=verify-full&sslrootcert=/run/postgres-ca/ca.crt
```

| Secret | Keys |
|---|---|
| unum-core | DATABASE_URL (role `core`, path `/core`); for S3 also CORE_FILES_S3_BUCKET, AWS_REGION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and optionally AWS_ENDPOINT |
| unum-hub | HUB_DATABASE_URL (role `hub`, path `/hub`) |
| unum-vault | VAULT_DATABASE_URL (role `vault`, path `/vault`) |
| unum-postgres-ca | ca.crt (trusted PEM CA bundle, mounted read-only at `/run/postgres-ca/ca.crt`) |
| unum-master-key | master.key (VAULT_KEY_FILE: `/run/keys/master.key`) |
| unum-capsule-db-key | capsule.key (CAPSULE_DB_KEY_FILE: `/run/capsule-db/capsule.key`) |

Each encryption or derivation key must be **32 raw random bytes** after Secret decoding, not hex or text with a trailing newline. Generate the two keys independently, keep separate backups and restore the original keys with existing data. Both files are mounted read-only, not imported as environment values. The PVC overlay selects only DATABASE_URL from unum-core; configure any additional server settings explicitly in your own overlay.

## Access

The browser NetworkPolicy permits inbound CDP only from the server Pod. This requires enforcement by the CNI; standard kindnet alone does not enforce it. Do not expose port 9222. The runtime must support unprivileged user namespaces and a compatible seccomp profile; if RuntimeDefault blocks Chromium, install an approved Localhost profile and configure it in the overlay. Never disable the Chromium sandbox. Check the browser egress policy against your CNI, node and internal address ranges before use.

For initial setup use the code from the core logs via a private port forward to service/core on port 7000. Expose only core via HTTPS for remote clients; enable WebSocket forwarding. Shell access requires a user to pair and run envd separately. For server recovery see the repository README.

### Browser on containerd nodes

If the browser log reports `No usable sandbox`, a compatible node-local seccomp profile may be required. The release bundle includes `security/seccomp.json` and its license (source tree: `deploy/security/`). Review the profile and checksum with the cluster administrator. Provision the approved file on eligible nodes under the kubelet seccomp root before selecting `securityContext.seccompProfile: {type: Localhost, localhostProfile: unum-browser.json}` on the browser container. The filename must match the installed file. Keep the browser non-root, `allowPrivilegeEscalation: false`, and all capabilities dropped. Verify readiness after rescheduling. Do not switch to Unconfined or pass `--no-sandbox`.
