# Unum repository guidance

Read `README.md` for the architecture. Keep these invariants:

* One unum-server process owns the API, env-hub, Vault and browser modules.
  Run model-generated JavaScript only in disposable `unum-server runtime`
  children. The parent authorizes all host calls. This is crash isolation,
  not a separate OS security boundary. Environment operations go through env-hub.
* No service mounts a container runtime socket or manages containers.
* Server persistence must work without PVCs: structured state in SQLite or
  PostgreSQL, objects in local storage or S3, deployment keys supplied by
  secrets. In external mode, no required writes to the container filesystem.
  Users operate all environments. Bundle one envd with Compose and Kubernetes;
  pair it once. Never provision, restart, back up, reset or destroy user
  environments. Unlink only revokes pairing. No multi-replica support. Test
  restart with a fresh filesystem; do not assume multi-replica coordination.
* Running envd grants full shell access as the OS user. Never enable it remotely.
* Deployment maintenance exception: only when the operator explicitly requests
  it, a coding agent may replace, reset or re-pair the existing bundled
  `sandbox-1` in the specified Compose or Kubernetes deployment. Perform only
  the requested actions. Erasing workspace data requires explicit approval.
  This exception does not let Unum manage environments or enable shell access
  on other devices or environments.
* The Flutter app is one codebase for web, mobile and desktop. The web build
  is served by core. Desktop releases offer local hosting or a remote URL;
  mobile apps ask for a remote URL. Hosting does not enable envd or sharing.
* Never return the LLM API key or session tokens other than at creation.
* Wire types live only in `crates/proto`. When they change, update the Dart
  mirrors in `app/lib/src/core_client.dart`.
* Conversations are global or belong to a project (a folder in one
  environment). Read the project folder's AGENTS.md and skills from its
  environment every turn and never copy them into Unum.
* All enabled MCP servers are global. Their tools are available in both
  global and project conversations, regardless of which environment hosts
  them. Identify the execution environment to the agent; do not use it to
  restrict MCP visibility or calls.
* Device capabilities are offered by the device itself (Settings → This
  device); nothing remote turns one on. "This computer" runs the bundled
  envd only with local consent for the current server (`--exit-with-stdin`).
* Sandbox secrets are readable by the agent by design. Credentials in the
  vault (sign-ins, tokens, saved browser state) are never readable by the
  agent, core or any environment; only the vault and, for typing a sign-in
  into a page of its own origin, browser-hub handle their values.
* browser-hub alone drives one operator-run Chromium over private CDP. Each
  session owns a disposable context. Sign-in state is sealed in the vault.

## Checks

Work in WSL2/Linux. One command runs everything:

```bash
scripts/test.sh                 # all checks and suites (about 90 s)
scripts/test.sh e2e ui-mcp      # some suites
scripts/test.sh 'ui-requests*4' # a suite 4 times side by side (flakiness)
```

* Tests never call a real LLM. `scripts/mock_llm.py` is an OpenAI-compatible
  server that plays scripts written into the chat message (`@call tool
  {args}`, `@say text`, `@count`, `@slow`, `@fail`; see its docstring). Write
  new chat tests as scripts: they check Unum, not a model's choices, and
  give the same result every run.
* Checks and builds run in parallel, then every suite gets its own stack
  (`STACK=unum-t<n>`, own networks, volumes, ports and Docker names) with its own
  mock LLM, MCP test server and test site, all side by side. Keep suites
  independent and keep a suite under about a minute; split long ones into
  parts instead (see `ui-flows`, `ui-tour`).
* No fixed sleeps longer than needed and no long timeouts: with the mock a
  step answers in milliseconds, so a wait over a few seconds is a bug.
* Logs and screenshots: `out/test/<suite>.log`, `out/test/<suite>.out/`.
* On WSL2 the loop also runs natively on the Windows host: `desktop-windows`
  (Windows build of the desktop integration test) and `android` (the phone
  test on the dedicated `unum_test` emulator, Google APIs image without Play
  Store so adb needs no confirmation). Both check out the pushed commit in
  `%USERPROFILE%\Workspaces\tinyrack\unum`, so push before running them.
  Never use another project's emulator.
* Debug builds include the Marionette binding (driving the app over the VM
  service, `debugPrint` in its logs); release builds do not.
* `scripts/smoke.sh` (paired environment status) is not part of the loop yet.

## Live preview

The user watches progress on http://localhost:7000. After every meaningful
change (and at the end of every task), redeploy it:

```bash
scripts/dev-deploy.sh          # server (web + API); --all also rebuilds browser and sandbox
```

Data is reset on every deploy. `DB=postgres scripts/dev-deploy.sh` runs the
same stack on Postgres; check both after a schema change. The live preview
uses the real LLM from `deploy/.env`; tests never do. Migrations live per backend in `crates/core/migrations/{sqlite,postgres}`. The server comes up unconfigured with the fixed
setup code `CORE_SETUP_CODE` from `deploy/.env` (default `DEV-SETUP`), and
`http://localhost:7000/?setup_code=DEV-SETUP&password=00000000` pre-fills it
and the admin password (`00000000`, also on the sign-in page). Always give the
user that URL. Never put the fixed code in production configuration.

UI changes: check them in a real browser with `scripts/ui` (Playwright over
Flutter's semantics tree, see `scripts/ui/README.md`). Look at the desktop and
mobile screenshots in both dark and light mode before calling a UI change
done. Do not drive the UI with desktop automation (CUA).

## Product terminology

* In user-facing text call the assistant Unum and the credential store
  Vault (ko: 볼트, ja: ボールト). A saved JavaScript program running in Unum
  is a capsule (ko: 캡슐, ja: カプセル), distinct from the Unum client and
  external apps. Use capsule_* tools, the capsule argument and capsule routes
  and storage names without aliases. Update all three ARB locales together.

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
* Use TRListCard (Section.list for titled settings) for divided lists and
  TRNavigationGroup for undivided navigation. Keep headings, separators and
  gaps out of individual rows. Use TRDividedRows only inside an existing
  section. Match loading and loaded geometry, including lazy lists. Compare
  measured edges and gaps, not just tokens. Check custom builders manually;
  run `flutter pub run tinyrack_ui:tinyrack_ui_check --strict` in app/.
  Fix violations upstream or migrate the composition; don't suppress them.
