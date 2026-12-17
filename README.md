# AGENT (working title)

A personal AI assistant whose agent runtime is separated from the
environments where code runs. A broken environment never takes the agent
down, and the agent can repair it.

Design document: https://notes.winetree94.com/doc/agent-ai-UXkZppJtfh

## Layout

```text
crates/
  proto/     wire types shared by every component
  core/      agent-core: client gateway (WebSocket + REST) and agent loop
  env-hub/   execution environment hub: providers, envd endpoint, watchdog, repair
  envd/      daemon inside every environment (sandbox or "My Computer")
app/         Flutter client (tinyrack_ui), mobile and desktop
deploy/      Dockerfile and compose stack for local development
scripts/     smoke tests
```

```text
Flutter app ──ws/REST──► core ──HTTP──► env-hub ◄──ws (dial-home)── envd (sandbox-1, sandbox-2, …)
                          │               │ docker.sock                 envd (my-desktop)
                          └─► LLM API     └─► creates / snapshots / rebuilds containers
```

* core never executes generated code. It only talks to env-hub.
* env-hub is the only component with the Docker socket.
* Sandboxes join the `agent-sandbox` network and cannot reach core.
* Secrets inside a sandbox are readable by the agent by design. Browser
  credentials (planned vault) are the only secrets kept from the agent.

## Environments

| Provider | What | Capabilities |
|---|---|---|
| `docker` | Container started by env-hub. Runtime `runc` or `runsc` (gVisor) per environment. | exec, fs, snapshot, rebuild |
| `node` | envd running on its own, e.g. your computer. | `--mode read-only`: fs read only. `--mode read-write`: fs read/write + exec. Always limited to `--root` directories. |

Recovery ladder (`POST /envs/{name}/repair`): `kill_processes` → `restart` →
`rollback` (snapshot, keeps `/workspace`) → `rebuild` (base image, keeps
`/workspace`). The env-hub watchdog walks restart → rollback → rebuild
automatically when a Docker environment stays down for 30 s.

## Run locally (WSL2 / Linux, Docker Engine)

```bash
cp deploy/.env.example deploy/.env      # set tokens and LLM_* values
docker compose -f deploy/compose.yaml --profile build build
docker compose -f deploy/compose.yaml up -d

# smoke test (no LLM needed)
cargo build -p envd
HUB_API_TOKEN=<HUB_API_TOKEN> scripts/smoke.sh

# client
cd app && flutter run -d linux          # or macos, windows, android, ios
```

Connect the app to `http://127.0.0.1:7000` with `CORE_TOKEN`.

### gVisor

Install `runsc`, register it in `/etc/docker/daemon.json`, restart Docker,
then create sandboxes with runtime `runsc` or set `HUB_DEFAULT_RUNTIME=runsc`.

```json
{ "runtimes": { "runsc": { "path": "/usr/local/bin/runsc" } } }
```

### Connect "My Computer"

Create a `node` environment in the app, then run envd with the pairing token:

```bash
ENVD_HUB_URL=ws://127.0.0.1:7100 ENVD_NAME=my-desktop ENVD_TOKEN=<token> \
  envd --mode read-only --root ~/Documents
```
