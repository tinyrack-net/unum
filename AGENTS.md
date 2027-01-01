# Unum repository guidance

Read `README.md` for the architecture. Keep these invariants:

* One unum-server process owns the API, env-hub, Vault and browser modules.
  Run agent and capsule backend JavaScript only in disposable
  `unum-server runtime` children. Frontend exceptions: capsule HTML/CSS/JS
  may run in an isolated, unprivileged browser context, never in the Unum
  document. Use the effective capsule Run permission for screen JavaScript,
  public Internet access, tools and captures. Allow (including inherited global Allow)
  is standing consent across source revisions. Ask requires explicit consent
  for the exact revision or draft; Deny always blocks that operation even
  after earlier consent. Never convert Allow into a saved per-source grant.
  Disclose possible data egress. Keep personal data and Vault credential use
  separate. Enforce transport restrictions and credential scope. Preserve isolation
  and revision checks even when execution needs no prompt.
  Do not expose Unum credentials, arbitrary host calls or privileged bindings.
  Restrict the bridge to the approved capsule, session, view and revision; disable
  it on navigation, revocation or disposal. HTML attachments may execute inline
  JavaScript only after explicit consent for the current snapshot in the detail
  viewer. Keep all automatic previews inert. Use an opaque sandbox without
  host bindings, credentials or API access, restrict network and navigation,
  disclose residual egress risk and discard execution on stop or viewer exit.
  Exception: `file_preview` may run HTML the agent wrote itself (never uploads,
  environment files or copies of them) in the offline preview browser when the
  owner's permissions allow it: Allow all, or a rule allowing the tool, is
  standing consent. Otherwise ask; one consent may cover a chat. Ask and block
  rules and agent profile limits always win. Never run it unattended.
  The parent authorizes all host
  calls. This is crash isolation,
  not a separate OS security boundary. Environment operations go through env-hub.
* No service mounts a container runtime socket or manages containers.
* Capsule execution is stateless. Each request, form submission and tool call
  takes complete explicit inputs. Keep page state in memory only. Use the source
  revision for concurrency checks, never as a guarantee against duplicate external
  actions. Do not replay uncertain writes.
* Server persistence uses one PostgreSQL database and one `DATABASE_URL` for an
  ordinary database owner. Let the driver handle TLS from the URL. Migrate on
  startup with separate SQLx histories in `public` (Core), `unum_hub` and
  `unum_vault`. Do not require privileged setup or optional extensions.
  Support Docker Compose and Kubernetes, with objects on a volume/PVC or S3.
  Supply the external Vault key as a secret. In external mode, no required
  writes to the container filesystem.
  Users operate all environments. Never provision, restart, back up, reset
  or destroy user environments. Unlink only revokes pairing. No multi-replica support. Test
  restart with a fresh filesystem; do not assume multi-replica coordination.
* Running envd grants full shell access as the OS user. Never enable it remotely.
* A new account has no execution environments. Only explicit pairing grants
  access; never infer a default host from an environment name.
* The Flutter app is one codebase for web, mobile and desktop. The web build
  is served by core. Desktop and mobile releases connect to a server URL.
  Desktop envd and device permissions remain opt-in.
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
* Treat data accessible to envd as readable by the agent. Credentials in the
  vault (sign-ins, tokens, saved browser state) are never readable by the
  agent, core or any environment; only the vault and, for typing a sign-in
  into a page of its own origin, browser-hub handle their values.
* browser-hub alone drives a dedicated browser over private CDP.
  Do not bundle the server or Chrome with desktop clients. Each session owns a disposable context. Sign-in state is sealed in the vault.

## Agent prompts

* Expose capabilities, not strategies. Describe execution context, interface
  contracts, safety and consent boundaries. Leave planning, tool selection,
  delegation and workflows to the model and user-authored instructions.
  List skills as metadata without prescribing a loading procedure.

## Fast verification (Windows, macOS, Linux)

Use native Python 3.11+ from the repo root: `python scripts/verify.py test --plan`.
Below, `scripts/test` and `scripts/check` mean `python scripts/verify.py test`
and `python scripts/verify.py check`; use `python3` if needed. No WSL or Bash
is required for the default local path. Use a separate worktree per change;
there is no process limit across independent worktrees. Do not bypass locks
protecting outputs in the same tree.

* Inspect `scripts/test --plan --why`. Use `scripts/test --iterate` or named
  targets during edits. Before reporting run the final scoped `scripts/test`
  or identify the unverified portion and why. Do not count deferred work as a pass.
  Keep routine checks Docker-free. Do not run a Docker suite just
  because it appears under `Deferred`; use it when the change needs that
  integration or the user requests it. Docs alone need no builds.
  For focused repeats use `scripts/test --quick flutter:<name>` or
  `rust:<pkg>`. Never substitute a filtered result for final coverage.
  See [Tests](README.md#tests) for opt-in commands and host constraints.
  Prefer named native targets (`queue`, `vault`, `ui-files`, `mock-envd`).
  Never equate the mock envd contract with a real shell. Use an explicit
  container profile only for isolation, deployment or backend contracts.
  `--plan --observe-impact` is informational, never a coverage waiver.
  Preview named Docker suites through the same Python entry point. Do not
  switch hosts silently or treat unavailable suites as passed.
* Before reporting, explicitly run checks needed for shared code, security,
  contracts, persistence and affected platforms, or report gaps as unverified.
  Run database-backed Rust suites inside `tools/pg-capsule-fixture/workspace.py --root <pg18-usr> -- cargo test --locked --workspace` on Linux. Never supply a deployment database as a test fixture.
  Compose uses peer login `core` for database `core`. Native server fixtures use
  `NATIVE_PG_ROOT/<suite-id>/port` and role/database `unum` with a peer socket or
  loopback `unum.password` and optional `ca.pem`. Never reuse a claimed fixture.
  CI does not cover every suite. For schema changes, test PostgreSQL upgrades and run
  `scripts/test --profile external` for Postgres restore and S3. Run relevant native
  suites (`android`, `desktop-*`) last, once. Reserve `scripts/test --full --with-docker`
  for broad risk or explicit requests.
* Automated tests and CI must use scripts/mock_llm.py (@call,
  @say, @count, @slow, @fail). Keep suites independent and under a minute;
  prefer readiness signals over sleeps. Logs live in out/runs/<id>/.
* When explicitly authorized by the user, you may run isolated manual
  live LLM checks. Use only
  Bifrost at `https://llm.winetree94.com/v1` with model
  `opencode-go/deepseek-v4.1-flash`. Launch the manual check from the user's
  interactive login shell (`zsh -lic` in WSL, not just `zsh -lc`). The calling process
  must read `BIFROST_DEV_API_KEY` directly from its environment. If unavailable,
  stop; never substitute another credential, provider or model. Use synthetic
  inputs only. Never send private conversations, project data or real tool
  results. Never print, log, persist or put credentials in command arguments.
* Assume concurrent worktrees. Use the isolated runners; never stop another
  run, reset shared services, reuse mutable image tags or remove unrelated
  artifacts. Run Windows desktop tests directly on Windows. Keep optional
  WSL guest checks off unless explicitly requested on a dedicated test guest.
  Debug builds include Marionette; release builds do not.

## Visual feedback, not deployment

* Never run scripts/dev-deploy.sh, reset data, or update localhost:7000
  unless explicitly asked to deploy. This command resets server data.
* Capture affected screens with `uv run scripts/ui/capture.py` (scripts/ui/README.md).
  Use --widget for quick geometry checks. Verify web layout and interactions
  in real Chromium with Playwright (scripts/ui), not desktop automation.
  Inspect desktop and mobile, light and dark for visual changes. Only run
  full-stack flows when behavior depends on a backend.
* Send representative screenshots directly or link the actual artifacts.
  Report what changed, what passed, and relevant unverified checks. Do not
  substitute a localhost URL for a screenshot or claim skipped tests passed.

## Product terminology

* In user-facing text call the assistant Unum and the credential store
  Vault (ko: 볼트, ja: ボールト). A saved JavaScript program running in Unum
  is a capsule (ko: 캡슐, ja: カプセル), distinct from the Unum client and
  external apps. A capsule may have an owner view, tools, or both.
  Use capsule_* tools, the capsule argument and capsule routes
  and storage names without aliases. Update all three ARB locales together.

## Client

### Settings UX (required)

* Use `Preferences` for immediate preferences, `Collection` for lists with
  header creation, `Editing` for drafts, and `Detail` for inspection. Open
  entity editors as pages. Reserve dialogs for confirmations and one-shot
  tasks such as pairing, password changes and authentication.
* Editors must pass real `dirty`, `valid` and `busy` state to `Editing`.
  Header and Ctrl/Cmd+S share `onSave`; gate IME submission identically.
  Reject incomplete/invalid input inline. Protect pending drafts on exit.
  No immediate settings writes from draft fields or toggles. Retain drafts
  on failure without retaining submitted secrets. Never replay a partial save.
* Put destructive commands last. Use `settingsDangerRow` or
  `SettingsDangerZone`, with confirmation, no disclosure arrow and no
  execution while busy or dirty. Check authorization separately.
* A row opens details. Put a frequent independent action in a labelled
  trailing control. Do not repeat the list in a selector, stack a separate
  action row under a selector, or dedicate a card to a single button.
  Preserve touch targets. Use shared loading rows and empty/error states.
* CI runs `settings_ux_contract_test.dart`, `settings_surfaces_test.dart`
  and editor behavior tests. Extend their positive and negative cases when
  introducing a new pattern; do not bypass the framework or weaken checks.

### Layout and components

* Minimize layout shifts throughout the app. Keep content and controls in place
  as data loads or state changes so users can keep reading and interacting.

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
  run `python scripts/ui_check.py --strict` (cached tinyrack_ui_check).
  Fix violations upstream or migrate the composition; don't suppress them.

* Put `TRDisclosureRow` directly in a settings, card, divided or navigation
  list; use `.placeholder` with the same slots while loading. Use
  `TRCollapsible` for standalone bordered panels, `TRDisclosureButton` for
  short text toggles and `TRAccordion` for a coordinated standalone list.
  Keep headers noninteractive and use `TRDividedRows` rather than cards in
  revealed content. Keep content mounted through collapse. Use
  `TRChatToolDisclosure` for tool activity. Custom dock or folder triggers
  must expose expanded semantics and use `TRDisclosureRegion`; use
  `TRDisclosureIndicator` rather than switching chevrons by hand. Never
  mark an ordinary command such as load more with a disclosure chevron.
* `TRDisclosureButton` is an inline text action, not a ghost command. Use
  `TRTextField.help` for contextual help, not a detached sibling. Keep the
  explanation in the revealed content, not a repeated helper line. Never
  offset individual labels or make a command's padding asymmetric.
