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
* core stores settings, sessions and conversations in SQLite (default, a file
  in the data volume) or Postgres (`DATABASE_URL=postgres://...`, compose
  profile `postgres`). Data from the earlier JSON files is imported once.
* env-hub is the only component with the Docker socket.
* Sandboxes join the `agent-sandbox` network and cannot reach core.
* Secrets inside a sandbox are readable by the agent by design. Secrets in
  the vault (logins, API tokens, OAuth tokens) are kept from the agent.
* The vault (`crates/vault`) seals every value with AES-256-GCM under a master
  key only it holds, and sits on the internal `secrets` network that only core
  joins. Its API returns ids and metadata, never values; it opens a secret
  only to act with it (`POST /proxy` sends a request to the secret's own
  origin, never following redirects). `scripts/vault-check.sh` verifies this.

## Environments

| Provider | What | Capabilities |
|---|---|---|
| `docker` | Container started by env-hub. Runtime `runc` or `runsc` (gVisor) per environment. | exec, fs, snapshot, rebuild |
| `node` | envd running on its own, e.g. your computer. | `--mode read-only`: fs read only. `--mode read-write`: fs read/write + exec. Always limited to `--root` directories. |

Recovery ladder (`POST /envs/{name}/repair`): `kill_processes` → `restart` →
`rollback` (snapshot, keeps `/workspace`) → `rebuild` (base image, keeps
`/workspace`). The env-hub watchdog walks restart → rollback → rebuild
automatically when a Docker environment stays down for 30 s.

## Install

1. Deploy the server with Docker Compose:

   ```bash
   cp deploy/.env.example deploy/.env   # set HUB_API_TOKEN; LLM_* are optional defaults
   docker compose -f deploy/compose.yaml --profile build build
   docker compose -f deploy/compose.yaml up -d
   docker compose -f deploy/compose.yaml logs core | grep "setup code"
   ```

2. Open `http://<host>:7000` in a browser. core serves the Flutter web
   client. The setup wizard asks for the setup code from the logs, an admin
   password and the LLM (any OpenAI-compatible API), and can create the first
   sandbox.

3. Install the mobile or desktop app (the same Flutter app), enter the same
   server address on first launch and sign in with the admin password. Each
   device gets its own session, revocable in Settings → Devices.

Server state (admin password hash, LLM settings, device sessions) lives in the
`core-data` volume. The LLM API key is never returned by the API.

When the LLM endpoint is a Bifrost gateway, core asks Bifrost not to inject its
own MCP tools; AGENT only uses its `env_*` tools.

## Conversation context

Type `/` in the composer for commands. `/context` reports the estimated input
budget, `/compact [focus]` requests a handoff without starting a normal reply,
and `/help` lists commands. Escape a leading slash with `//`.

Core checks the active model before each generation, including after tools.
At 80% of the available history budget it summarizes older exchanges in bounded
batches with that same model. Switching models affects the next turn, not
other idle chats. The original transcript stays available; expand the compact
marker to inspect the handoff. Summaries can lose details and incur model fees.
Settings → Language model → Context window overrides provider metadata and
built-in model limits. Unknown models default to 32,768 tokens. Counts are
estimates, particularly for models without a matching tokenizer.

Run `scripts/test.sh ui-context` for the mock switch and command flow, or
`cargo test -p agent-core million_to_256k -- --ignored` for the large fixture.

## Tests

```bash
scripts/test.sh            # everything, in parallel, against a scripted mock LLM
cargo build -p envd && HUB_API_TOKEN=<token> scripts/smoke.sh   # env-hub alone
```

`scripts/test.sh` runs the Rust and Flutter checks and builds the images,
then starts one isolated stack per suite (API end-to-end, vault, browser,
MCP, and Playwright UI suites) and runs them side by side. No real LLM is
called: `scripts/mock_llm.py` answers with scripts written into each chat
message. See AGENTS.md.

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
