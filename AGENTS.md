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

## Live preview

The user watches progress on http://localhost:7000. After every meaningful
change (and at the end of every task), redeploy it:

```bash
scripts/dev-deploy.sh          # core (web + API); --all also rebuilds env-hub and sandbox
```

Data is reset on every deploy. `DB=postgres scripts/dev-deploy.sh` runs the
same stack on Postgres; run `scripts/e2e.py` against both after a schema
change. Migrations live per backend in `crates/core/migrations/{sqlite,postgres}`. The server comes up unconfigured with the fixed
setup code `CORE_SETUP_CODE` from `deploy/.env` (default `DEV-SETUP`), and
`http://localhost:7000/?setup_code=DEV-SETUP&password=00000000` pre-fills it
and the admin password (`00000000`, also on the sign-in page). Always give the
user that URL. Never put the fixed code in production configuration.

UI changes: check them in a real browser with `scripts/ui` (Playwright over
Flutter's semantics tree, see `scripts/ui/README.md`). Look at the desktop and
mobile screenshots in both dark and light mode before calling a UI change
done. Do not drive the UI with desktop automation (CUA).

## Client

* `~/Workspaces/tinyrack/tinest` is an abandoned, unfinished project. It may
  be read for ideas, but never copy from it or treat it as a correct
  reference; verify against the package source, docs and actual behavior.

* `tinyrack_ui` is consumed as a git dependency pinned to a commit of
  tinyrack-net/design, not a pub.dev release. Design-system defects and
  missing components are fixed in `~/Workspaces/tinyrack/design`, committed
  and pushed straight to its `main` (no PR, no release), then pinned here.
  Use `scripts/design-push.sh "<commit message>"`: it runs the design
  system's checks, commits and pushes only when they pass, and pins the new
  commit (`scripts/bump-tinyrack-ui.sh` pins an existing one). Never work around a design-system problem in
  this app. Keep new entries under `## Unreleased` in the package changelog.
* Spacing, alignment and sizing are design-system contracts. When a control
  looks off (placeholder not centered, uneven insets, wrong height), fix it
  in the component and add a geometry test there (rendered height equals the
  control token, text centered in the box, equal insets) so a clean consumer
  never sees it. Reusable app widgets (e.g. the chat composer) belong in the
  design system; the app only composes them and does not tune paddings.
