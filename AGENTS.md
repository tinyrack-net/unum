# AGENT repository guidance

Read `README.md` for the architecture. Keep these invariants:

* core (`crates/core`) must never execute model-generated code or touch the
  Docker socket. Everything that runs in an environment goes through env-hub.
* env-hub is the only component with the Docker socket.
* envd enforces access mode and roots locally. Never add a remote path that
  raises a "My Computer" environment's mode or roots.
* The Flutter app is one codebase for web, mobile and desktop. The web build
  is served by core; native apps ask for the server URL on first launch.
* Never return the LLM API key or session tokens other than at creation.
* Wire types live only in `crates/proto`. When they change, update the Dart
  mirrors in `app/lib/src/core_client.dart`.
* Sandbox secrets are readable by the agent by design. Only browser
  credentials (planned vault) are hidden from the agent; never pass them
  through any environment.

## Checks

Work in WSL2/Linux.

```bash
cargo fmt --all && cargo clippy --workspace --all-targets -- -D warnings
docker compose -f deploy/compose.yaml --profile build build
docker compose -f deploy/compose.yaml up -d
cargo build -p envd && HUB_API_TOKEN=<token> scripts/smoke.sh

cd app && dart format lib test && flutter analyze && flutter test
```

## Client

* Use the published `tinyrack_ui` release from pub.dev. If it cannot do
  something reusable, fix it upstream in tinyrack-net/design instead of
  working around it here.
