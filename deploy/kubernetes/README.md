# Single-user Kubernetes deployment

Build the Compose images and use Kustomize `images` to point at your own registry or load the six images into your cluster. Use a dedicated namespace with a NetworkPolicy-capable CNI. No PVC, Docker socket, operator, or Kubernetes API access is required. The single Chromium Pod accepts CDP only from browser-hub. Do not expose port 9222. The runtime must support unprivileged user namespaces and a compatible seccomp profile; if RuntimeDefault blocks Chromium, install an approved Localhost profile and configure it in the overlay. Never disable the Chromium sandbox. Check the browser egress policy against your CNI, node and internal address ranges before use.

Create these Secrets in that namespace using your secret manager. Use nonempty values, three separate PostgreSQL databases/roles and an existing S3 bucket. Never commit credentials.

| Secret | Keys |
|---|---|
| agent-core | DATABASE_URL, CORE_FILES_S3_BUCKET, AWS_REGION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, HUB_API_TOKEN, VAULT_API_TOKEN, BROWSER_HUB_TOKEN; optionally AWS_ENDPOINT |
| agent-hub | HUB_DATABASE_URL, HUB_API_TOKEN (same as core) |
| agent-vault | VAULT_DATABASE_URL, VAULT_API_TOKEN (same as core), VAULT_BROWSER_TOKEN |
| agent-browser-hub | BROWSER_HUB_TOKEN (same as core), VAULT_BROWSER_TOKEN (same as vault) |
| agent-master-key | master.key (32 raw bytes, not a hex string; retain for restores) |
| agent-pairing | token (unique 32+ character random string for sandbox-1) |

Use a different random token for each purpose. The initial environment is paired once per hub DB. Keep the pairing token stable across updates. Do not share service credentials with the sandbox.

```sh
kubectl --context "$CONTEXT" -n "$NAMESPACE" apply -k deploy/kubernetes
kubectl --context "$CONTEXT" -n "$NAMESPACE" logs deployment/core
kubectl --context "$CONTEXT" -n "$NAMESPACE" port-forward service/core 7000:7000
```

Use the setup code from the core logs at http://localhost:7000. Expose only core via HTTPS for remote clients; enable WebSocket forwarding. The default environment can reach env-hub and cluster DNS only. Customize egress for package downloads if needed. The sandbox workspace is temporary; change its volume before deployment if persistence is required. Disconnecting in the app does not stop the Pod or remove files. Manage the Deployment and its backups yourself. For server recovery see the repository README.
