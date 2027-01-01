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

Use one dedicated PostgreSQL database with an ordinary login as its owner. No superuser, role creation or database creation privileges are needed. The server runs migrations automatically at startup. Start with a fresh database; this does not merge legacy multi-database installations.

Set TLS options in `DATABASE_URL`. For network connections prefer `sslmode=verify-full` with a matching DNS name. For a private CA, mount your own read-only Secret in an overlay and set `sslrootcert` to the mounted file in the URL.

## Required Secrets

Supply these in the same namespace via your secret manager. Never commit credentials.

| Secret | Keys |
|---|---|
| unum-core | DATABASE_URL (database owner); for S3 also CORE_FILES_S3_BUCKET, AWS_REGION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and optionally AWS_ENDPOINT |
| unum-master-key | master.key (VAULT_KEY_FILE: `/run/keys/master.key`) |

The Vault key must be **32 raw random bytes** after Secret decoding, not hex or text with a trailing newline. Back it up and restore the same key with existing data. It is mounted read-only. The PVC overlay selects only DATABASE_URL from unum-core; configure any additional server settings explicitly in your own overlay.

## Access

The browser NetworkPolicy permits inbound CDP only from the server Pod. This requires enforcement by the CNI; standard kindnet alone does not enforce it. Do not expose port 9222. The runtime must support unprivileged user namespaces and a compatible seccomp profile; if RuntimeDefault blocks Chromium, install an approved Localhost profile and configure it in the overlay. Never disable the Chromium sandbox. Check the browser egress policy against your CNI, node and internal address ranges before use.

For initial setup use the code from the core logs via a private port forward to service/core on port 7000. Expose only core via HTTPS for remote clients; enable WebSocket forwarding. Shell access requires a user to pair and run envd separately. For server recovery see the repository README.

### Browser on containerd nodes

If the browser log reports `No usable sandbox`, a compatible node-local seccomp profile may be required. The release bundle includes `security/seccomp.json` and its license (source tree: `deploy/security/`). Review the profile and checksum with the cluster administrator. Provision the approved file on eligible nodes under the kubelet seccomp root before selecting `securityContext.seccompProfile: {type: Localhost, localhostProfile: unum-browser.json}` on the browser container. The filename must match the installed file. Keep the browser non-root, `allowPrivilegeEscalation: false`, and all capabilities dropped. Verify readiness after rescheduling. Do not switch to Unconfined or pass `--no-sandbox`.
