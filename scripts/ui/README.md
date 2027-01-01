# UI debugging

## Capture first

Use the app's real widgets and in-process demo backend without a live account,
Docker, deploy/.env or localhost:7000. Install Playwright Chromium if needed
(uv run --with playwright playwright install chromium).

```bash
scripts/capture chat.new settings.mcp
scripts/capture chat.streaming --device mobile --theme dark
scripts/capture env.loading env.error settings.mcp.empty
scripts/capture chat.new --before out/captures/<previous-id>
scripts/capture chat.new --watch --device mobile --theme light
scripts/capture chat.new --widget
```

Use IDs from Scenario.all in app/lib/src/demo/demo_panel.dart (including
settings.<category-slug>). For example chat.approval, chat.markdown,
chat.attachments, env.default, auth.setup, settings.scheduled-tasks.
Use a separate argument per scenario; device and theme accept comma lists.
Default: desktop 1280×800 (fine), tablet 820×1180 and mobile 390×844 (coarse) in light and dark. Inspect the
PNGs, then share out/captures/<id>/overview.png. The manifest records dimensions,
mode, elapsed seconds and optional pixel-change bounds. Compare images show
before, after and absolute difference in that order. Compare like-for-like;
animations and dynamic data can differ without a regression.

* Default: a dedicated profile build cached per checkout, served briefly on
  loopback to isolated Playwright Chromium contexts. --rebuild bypasses the
  cache (use after editing external package sources). Cold builds can be slow.
* --watch: hold the debug web compiler in the foreground while editing Dart.
  Enter requests a hot restart and captures again; q or EOF closes it. Restart
  the command after dependency/asset changes. One capture command per checkout
  at a time. Timings exclude initial compiler startup in watch mode.
* --widget: render with Flutter test and bundled fonts for geometry checks.
  Native build hooks can make a cold run slower than cached web rendering.
  Widget screenshots do not verify browser behavior.

## Browser dialogs

Use the normal app profile build, not the demo build, for the sealed viewer.
Playwright intercepts the chat and viewer sockets and uses synthetic keys and
site text. It checks all four kinds before a frame, including an obscured prompt,
explicit decisions and the origin and ID of each encrypted reply. The separate
approval scenario uses the demo backend.

```bash
(cd app && flutter build web --profile --no-web-resources-cdn --no-wasm-dry-run -o build/dialog-after)
uv run scripts/ui/browser_dialog.py out/dialog-after
uv run scripts/ui/capture.py chat.request.dialog
```

For a baseline use `--before --web app/build/dialog-before` with an unmodified
profile build and a separate output folder. The original viewer stays on its
connecting screen when a dialog blocks the first frame.

## Goal controls

Run from the repository root. Use the normal app entry point, not the demo
build. The check serves static files on loopback and intercepts API and
WebSocket traffic in Chromium; it does not need a server or an LLM.

```bash
(source scripts/toolchain.sh && cd app && flutter build web --profile --no-web-resources-cdn --no-wasm-dry-run -o build/goal-after)
uv run scripts/ui/goal.py out/goal-after
```

To capture the queue alone, pass `--before --web <baseline-web-build>` and
use a separate output directory. The main check covers the queue and Goal
buttons, layer contents, pause/resume/clear, slash commands and incoming
status updates in both themes at desktop and phone sizes. It checks client
wire messages, not server execution or persistence.

A separate chat starts without a goal. The check sends ordinary text, verifies
`user_message`, then simulates `goal_create` activity and queued follow-ups.
On the same socket, `goal_changed` alone must reveal **Goal · Active** beside
the queue. Clicking it must show the objective and enabled Pause and Clear
controls while Stop is still visible. No `/goal`, reopen or `turn_done` is
needed. Compare `agent-running`, `agent-pill` and `agent-active` PNGs for each
viewport and theme. Use `--web <path>` to select a current profile build.

## Capsule live refresh

`capsule_refresh.py` checks the page bridge and demo screens. The live check
builds the server and web app and runs them with temporary data, Chromium and a
synthetic signed-in https site. It needs no Docker and leaves the https-only
rule in place. Run it by hand after changing refreshes; it takes a few minutes
and is not part of a named suite.

```bash
uv run scripts/ui/capsule_refresh_live.py out/capsule-refresh-live
```

## Optional manual server (not a completion step)

The Flutter web build is driven with Playwright through Flutter's semantics
tree, the same tree screen readers use. No screen scraping or desktop
automation: selectors are visible labels, and failures print the tree.

```bash
scripts/ui/dev.sh build    # flutter build web --profile (source maps)
scripts/ui/dev.sh start    # prints dynamic URL and setup code; fresh data
uv run scripts/ui/tour.py <printed-url> <setup-code> out/ [--chat]
uv run scripts/ui/probe.py <printed-url> shot.png dark 1280x800
scripts/ui/dev.sh stop
```

`tour.py` walks setup, chat (with `--chat` it sends a real message), the
environments page, the add dialog, settings, the mobile drawer and sign-in.
Every screen is saved at desktop (1280x800) and mobile (390x844), dark and
light. It fails on page errors, console errors, and near-black pixels on a
dark background (invisible text).

`dev.sh start` needs `deploy/.env`.

Widget-level behavior (keyboard handling, IME composition) is covered by
`flutter test` in `app/test`.

## In-app UI demo

After setup and sign-in, tap **Unum version** five times in Settings → About.
Enable **UI demo mode** in Developer options. Drag the floating button to move
it, or tap it to open the panel. Browse the categories or
search across them. Controls changes list and chat states and can hold or fail
the next API request or chat send. Reopen Controls to resume a held request.
Use the bookmark button to save a named screen and its applied options locally.
Long-press the middle of the right edge to restore hidden controls.

Run `uv run scripts/ui/demo.py http://localhost:7000 out/demo` to exercise
the developer switch, drag, navigation and exit against a mocked signed-in session.

## Provider connections

`model.create.*`, `model.account*` and `model.edit.*` open one step or failure
of the shared connection flow against a stateful in-process API. Live scripts
finish first-run setup through `setup_fixture.setup`, which checks the server
environment's mock endpoint and saves that draft. Secrets exist only in the
open form: assert wire bodies with `app/test/support/connections.dart`, and
never add a key or sign-in result to an error, log or cache.

## In the test loop

`scripts/test.sh` runs `flows.py` (desktop and phone parts), `tour.py`
(setup and settings parts), `requests.py`, `mcp.py` and `browser.py`, each on
its own stack. Only declared consumers start the scripted mock LLM, MCP or
test site. Offline signed-in API mocks use `account_fixture.py` for `/api/me`
instead of returning an empty list. Chat messages in these scripts are
mock scripts (`@call ...`, `@say ...`).

## Navigation and chat flows

Against a freshly deployed stack:

```bash
uv run scripts/ui/flows.py http://localhost:7000          # setup, routes, history, chat, phone
uv run scripts/ui/motion.py http://localhost:7000 out/motion # phone push/pop transitions animate
```

`flows.py` exits with the number of failed checks. It covers deep links,
reload, browser back/forward, the in-app Back button, settings categories on
desktop and phone, streaming, stop, conversation addresses, restore after a
reload and delete. The ui-motion suite records video with a mock session, because a page
transition is faster than screenshots, and fails when a navigation cuts
instead of animating.

Typing right after a click: Flutter web attaches its text input a few
milliseconds after focus, so keys sent in the same instant are lost. A person
cannot hit that window; scripts wait 200 ms after focusing a field.

### Settings pattern contracts

`app/test/ui_contracts_test.dart` is the executable inventory for settings
entry points. A new destination needs an explicit pattern and a demo route.
The test mounts the real screen and checks the visible `SettingsPage`, not
just its URL. Capsules live outside `SettingsCategory.destinations`.

For a list with `DemoFlag.loading` and `DemoFlag.error`, append `.loading`
or `.error` to its ready scene for web or widget captures. Explicit IDs win;
unsupported combinations fail instead of silently capturing a healthy page.
Use the **browse** route for scheduled tasks: the category is preferences.

```sh
scripts/test flutter:ui_contracts
scripts/capture settings.scheduled-tasks.browse.loading settings.scheduled-tasks.browse settings.scheduled-tasks.empty settings.scheduled-tasks.browse.error
```

First audit slice: MCP, environments, skills, Vault and scheduled task lists
exercise loading, first-read failure, empty and populated states. Use
`settingsCollection` for the state branches and `LoadingRows` for matching
row slots. Test row bounds with bundled fonts, not the test font. The
scheduled-task fixture checks a one-line title and two lines of metadata;
long localized content can legitimately wrap. This inventory does not yet
cover all editors, dialogs, refresh failures, focus or keyboard behavior.

The geometry matrix includes the five lists above and Account → Devices.
At compact and wide widths it compares the first resource row's rectangle,
label start and trailing edge. Compare the outer edge for unlike actions
(e.g. a read-only lock versus a switch). Use `statusBadge` for a status
label, `descriptionLines` for fixed metadata lines and `wrapMetadata` for
single-line metadata expected to wrap on compact screens. These describe
representative loading slots; never truncate actual user content to fit.

For partial failures, cover both completion orders: an online-device error
must not hide pending sessions. Test cached permission refresh separately
from initial failure, and verify retry only reads. For filtering, check the
first frame after selection invalidation and the debounce interval, not only
the settled state. See `account_resources_test.dart`, `policy_refresh_test.dart`,
`live_settings_test.dart` and `live_notes_capsules_schedules_test.dart`.

### Collection architecture gate

`scripts/test flutter:settings_architecture` parses Dart in `lib/src/pages`
and is selected automatically for page and settings framework changes. The
normal Flutter CI suite runs it too. Diagnostics give file, line and column:

- UI-C01: pass the same error expression to the enclosing `SettingsPage` and
  `settingsCollection` so the retry banner and skeleton agree.
- UI-C02: never coalesce pending items to a list literal. Null is pending,
  an empty list is a completed read.
- UI-C03: the collection already owns `LoadingRegion`.
- UI-C04: list placeholders use `LoadingRows(settings: true)`; a grid can
  supply its own matching skeleton.

This is a syntax check, not data-flow analysis. Review extracted helpers and
conditional builders manually. When adding a collection, update the file
inventory and add a rendered state test. Check partial reads with
`scripts/capture env.default env.hosts-error`: the latter fails only the
host lookup, leaving the environment list and a read-only Retry visible.

### Shared creation and editor dismissal

Create one `CollectionCreate(label, invoke)` per screen and pass it to
`Collection(create: create)`. Use `create.empty(...)` for the first item;
pass a null callback to disable both controls. `SettingsEmptyState.clearFilters`
is for clearing search/scope instead. The generic action constructor is private.
Add a demo empty scene to the identity matrix in `ui_contracts_test.dart`.
Both architecture and rendered contracts run for changes to pages or the
settings framework.

For metadata dialogs, use `AppEditor` and track the original draft separately
from whether it can be saved. A modified but invalid draft still needs discard
confirmation. To exercise project dismissal in `chat.new`, open Add project →
New folder, enter a name and press Escape. The demo folder tree is in memory;
no environment connection is used.

`flutter:settings_architecture` also checks editor ownership in page code:

- UI-E01: an `AppEditor` must track actual opening values through `fields`
  or a nonconstant `changed` expression. Compare raw draft values even when
  validation fails; trimming and validation belong to submission.
- UI-E02: use `AppEditor` instead of placing a `TRTextField` or `TRTextarea`
  inside a plain `TRDialog`. An ephemeral `TRTextField` explicitly marked
  `TextInputAction.search` filters content and does not own a saved draft.

The syntax pass cannot follow extracted widgets, prove that all fields are
tracked, or verify that a search field is really a filter. Test dismissal
with a changed, invalid, and reverted draft. Verify that cancelling discard
retains input and closing a clean dialog does not prompt.

### Foreground reads and destructive actions

For a single-lane `SettingsAsyncAction`, use `runRead` and `retryRead` for a
repeatable read. `run` clears the retry and never stores its task. A command
followed by a refresh is still a command: do not wrap the pair in `runRead`.
Separate background readers must keep their generation and draft checks;
call `readFailed` inside `setState` only for the current read.

`confirmSettingsDanger` and `confirmDiscard` share one prompt implementation.
Concurrent callers do not inherit an approval, and each prompt accepts only
one answer. Callers still guard their own resource through completion (e.g.
provider removal excludes save). Never replay a mutation from page retry.

### Control vs visual sizes

The only owner of explicit control sizes is `app/lib/src/control_sizes.dart`.
Omit `uiSize` on normal controls. For a secondary action use
`UnumSize.secondary(context)` (32 desktop / 48 comfortable). Drawer rows use `navigation(context)` and `project(context)` independently
of drawer visibility. The composer uses a smaller painted face with a full
Comfortable hit target. Base sizes are minimums for scaled text.

`AppUiPolicy` separates input, density and viewport. Auto uses Android/iOS
or the initial primary Web pointer; changing the per-device preference never
switches input. Resize and rotate without changing density. Only a narrow,
tall touch window defaults to sheets. Route actions through `TRAdaptiveActions`,
`TRSelectPresentation.adaptive`, `TRAdaptivePanel` or `showAdaptiveEditor`.
Keep hover optional, especially for tablets. Prefer `TRFlowColumn` and
`TRActionGroup`; custom compositions resolve `AppGap.of(context)` rather
than choosing a raw spacing scale. Page rails and document coordinates are
layout constraints, not a proxy for the user's input device.

Use `TRVisualSize.sm` for compact badges, status glyphs and spinners. The
sidebar's 12px activity spinner is centered in a 32px menu slot. Never use
a visual's size as a tap target. Spacing, typography and breakpoint tokens
are not controls. Use `scripts/test flutter:control_size_policy` to check all
of `app/lib`, including prefixed enums, values lookups, shorthand arguments
and generated control metrics. No local opt-outs. Add rendered coverage for
new roles, including loading/loaded and hover/touch behavior.

### Ghost actions in framed surfaces

Align resting labels and icon boxes with the surrounding content, not the
outside of the button. Use the parent component's action slots (`TRDrawer`,
`TRPopover`, dialogs, request cards and code blocks) or an aligned direct
command in `TRSettingsForm`. Keep button padding symmetric and let the parent
reserve clearance for the full keyboard ring; never compensate with local
insets, transforms or smaller targets. `layout/row-action-padding` checks
known compositions. For custom wrappers, measure ink, hit bounds, pointer
feedback and keyboard focus separately. Test the closed, open and loading
states. On Files → Filters verify Reset aligns with Direction and only Apply
commits a new selection. On Account compare Revoke with the device menu.

### Painted action vs touch target

Use `TRChatRequestCard.actions` for a decision and its scope menu, with the
fallback in `secondaryActions`. Framed slots size the button face separately
from hit testing. Never replace an XL target with a smaller button to recover
white space. Check `chat.approval` against the inner card edge and the end of
the code preview, not just the button's widget box. Keep the paint centered in
its target when busy, pressed or focused. Under text scaling, preserve complete
labels before reducing button paint.

### Product composition contracts

Start with a page, section, divided list, or editor. For unframed content
use `TRFlowColumn.sections`, `.group`, `.fields`, or `.related`. Use
`TRActionGroup` for wrapping commands. Leave gaps to that parent. A custom
row, sliver, or viewport can use `TRLayoutGap` by relationship. Do not pick a
primitive by its current pixel value. The only primitive owners are
`product_layout.dart`, `shell_layout.dart`, `chat/chat_layout.dart` and
`files/file_layout.dart`. Share geometry with loading and scroll estimates.

Use `AppText` for product copy; slot text inherits unless a role explicitly
requires otherwise. Markdown and file HTML parsers also map document headings.
Use `AppAction` for command emphasis. Keep the actual Tinyrack constructor,
accessible label and typed callback visible to slot and interaction checks.
A destructive request must stay destructive even if also sensitive. The
visual policy never grants consent or decides whether to execute a command.

`test/layout_policy_test.dart` checks these boundaries on every app library
change. It also prints reference counts. Set `LAYOUT_POLICY_BASELINE_LIB`
to another checkout's app/lib for a second record. Counts are syntactic uses,
not numbers of screens, and include references inside policy owners.

### Write and retry ownership

Single-write credential editors use `EditorSubmission` with `AppEditor`.
Use `submitAction` for the primary command and `submit` on the final field.
Validate before dispatch. Keep cleanup specific to the credential type; the
command must not store the payload or register a retry. `SettingsAsyncAction`
separates `run` (writes) from `runRead` and `readFailed` (retryable reads).
Use `retryRead` directly, and `canRetryRead` for extra guards such as search
composition. Capture the query, selection and offset of a failed append;
retry that page, not the whole list. Discard obsolete results and callbacks.


### Command and collection contracts

Use `CommandLane.runCommand` for single-flight work, not a second mutable
busy flag. Default to one lane per page. Use stable resource IDs for
independent commands and separate opaque keys for page-level options. Never
use a secret in a key. `confirm` holds the reservation without starting the
spinner. `commandActive` disables a key; `commandRunning` shows actual work.
The result indicates admission, not domain success. No request is queued.

Use `runThenRead(write, read)` for refresh after a mutation. Only the read
can be retried. A partial batch may offer read-only reconciliation even if
the first refresh succeeded. `ResourceActions` handles independent reads
and per-key failures for MCP and skills. A stale section cannot overwrite a
newer read, including its error. UI-A01 checks duplicate busy fields and
UI-A02 rejects syntactically visible mutations in retryable callbacks.

### Reproducible web comparisons

```
scripts/capture settings.scheduled-tasks.detail settings.scheduled-tasks.edit settings.scheduled-tasks.duplicate --clock-ms 1782900000000
# Use the reviewed output directory from the previous run, not a fresh baseline.
scripts/capture settings.scheduled-tasks.detail settings.scheduled-tasks.edit settings.scheduled-tasks.duplicate --clock-ms 1782900000000 --before out/captures/<reviewed> --check-pixels
```

This opt-in gate compares every RGB pixel. Match the browser, fonts and host
time zone as well as the checked viewport, theme, capture mode and timestamp.
The test clock fixes wall time, not animation frames. Use only stable scenes.
Do not replace baselines automatically. Review manifest.json and the three
panels (before, after, difference) on failure. Widget and watch modes are
not interchangeable with profile Chromium.

### Interactive surfaces and PR comparison

Use `TRFieldAction.loading` for transient search work. Do not swap the action
for a spinner suffix: the field owns the entire action slot. A `TRContextMenu`
wrapping a focusable row uses `skipTraversal: true`; a passive label needs the
default keyboard stop. The adaptive composer can expand its 40px comfortable
send/stop surface into a 48px target without changing editor geometry. Leave
that decision to the composer. Keep queue message density scoped to messages,
not to the independent agent list. Exercise `chat.queue` by opening the pill,
editing the first queued message and cancelling, including with an IME open.

For PRs affecting the Flutter app or capture infrastructure, `visual-gate`
exports the PR base and merge commits into separate folders and compares
15 stable settings and library scenes (`SCENES` in `visual_gate.py`) in both themes
and all three device presets. It uses the same driver, browser and UTC clock for
both trees. Review failures in `visual-comparison`; it is not a mechanism to
approve or auto-update a baseline. Historical nonzero fixed-time manifests
without `clock_unit: ms` used the wrong Python Playwright unit and require
fresh captures. The CI job is PR-only; use `--check-pixels` for local review.


### Form density and loading

Keep the introduction with the first section. Use `TRFlowColumn.pageGroups`
for consecutive, separately titled groups of a long editor; keep normal fields,
list rows and heading/body gaps under their existing owners. `LoadingField`
is a type alias for `TRFieldSkeleton`: use `.input` for a growing text field
with helper text, and `lines` for a textarea. Use the same loading and loaded
slot layout, including toggle groups. Do not retain a zero-height child in a
flow when an action disappears: omit the child and its associated gap.

## Interaction surface gate

Run `scripts/test surfaces` with Playwright Chromium installed. Like the required
Flutter CI job (including pushes to main), it builds the offline capture entry
point. `out/surfaces` contains the Korean tool permissions group expanded in
both themes at desktop and phone widths. The gate checks parent vs child
bounds, hover and pressed paint at both edges, and unchanged neighbors.
These are invariants, not a comparison against an approved screenshot.

`flutter test` also audits direct rows in mounted demo forms, groups and
divided lists at normal and stress sizes. New interaction paths, custom
builders and overlays need explicit state tests: mount the actual host,
compare its bounds with the painted child, exercise the edges and verify
focus and loading transitions. Reproduce a bug on the old implementation
before accepting its fix. An unmounted route is not covered by the sweep.

For embedded fields, the settings form or divided list must receive each
field directly. Spread a list of fields or move the builder outside the group.
The strict checker rejects hidden field slots, and the demo audit also checks
mounted builders. A navigation row with an independent accessory is not a
single toggle: keep both targets separate. In the `model.edit` Chromium
scenario, URL hover defines the painted width. Protocol and auth must each
expose one labelled button, respond across label, gap and value, cover the
same edges without rounded inner corners, and leave adjacent rows unchanged.

The provider fixture checks a 48px short value row and 56px stacked URL
and key rows. Credentials guidance must remain visible outside the key row.
Authentication and advanced options have their own headings. Keep these constraints on the
fixture, not on arbitrary translated, scaled or multiline controls. The demo
sweep separately enforces a 48px minimum and checks simple fields where the
label fits. Changes must preserve all visible warnings and validation messages.


### Settings B contracts

One card per decision group. Section headings, ordinary explanations and risk
notices live outside the field rows. Put option details in the picker. Allow
inline validation, counters, and read-only or disabled reasons. Never move an
execution target, consent, cost, credential change or permission scope behind
an optional disclosure. Use muted labels, primary values and `inlineValue`
for short named settings (also on skeletons); keep URLs, secrets and prose
stacked. Use navigation rows for destinations, `disclosure: false` for single
commands and `TRDisclosureRow` with direct `TRDividedRows` for expansion.
Multi-select tools, weekday selectors, separate security switches and editor
footers retain independent actions. Use `TRTextRows(settings: true)` for
repeatable cells. Check both direction and large text in the UI package and
exercise new state paths from the app, not just a static screenshot.

## Session headers

`TRPaneHeader.standard` owns the navigation target, single-line title and
command group. Use neutral icons for navigation and secondary actions. Keep
one solid primary icon at the end of an editor header: Save (disk) or Create
(plus), with a localized accessible label. Save is disabled until the draft
differs from the saved values, including after a manual undo. Keyboard Save
must use the same availability as the button.

Keep panel chrome independent of the centered body. Use typed
`paneActions` (last is primary) or `TRPaneTrailing.icons` for stateful actions,
not local padding, button groups or a second action line. Use `WindowPane` for
native drag regions, or `TRFloatingPane(keepTitle: true, titleSurface: false)`
with one measured top inset. Never add a second transcript fade. Keep platform
window controls and viewer security indicators outside the scrollable body.

`scripts/test surfaces` runs the provider and session gates on the same offline
build. `scripts/ui/header_gate.py` records PNGs and verifies title ink after
scroll, navigation and action centers, and search transitions. CI runs both
before image publication and uploads failed captures. Also exercise actual
navigation and IME dismissal: mock layout alone cannot verify either.

## Long single turns

Use a local web profile build (`cd app` then `flutter build web --profile
--no-web-resources-cdn --no-wasm-dry-run`). From the repository root:

```sh
uv run scripts/ui/chat_perf.py --mode long-turn --width 390 --height 844 --rows 1284
```

Compare 1284, 5000 and 10000 raw entries, repeating each size at least three
times on the same idle host. Pass `--capture out/turn.png` for a visual check.
Only use `--allow-unbounded` for a legacy baseline. The fixture mirrors the
negotiated socket window (50 raw entries) and injects 40 tool call/result
pairs. `first_ms` includes fixture serialization, socket delivery and Flutter
work up to the first scene submission, not cold server loading, display
presentation or device frame times. `frame_work_ms` measures the time from
Flutter draw handling to scene submission (not rasterization). `raf_gap_ms` measures browser callback
spacing during the live updates, not Flutter frame rate.

Keep server cursor round trips and live controls covered in `rust:unum-core`;
exercise stale page reconciliation, scroll anchoring, collapsed groups and
live trimming in `flutter:transcript_paging` and `flutter:transcript_virtualization`.
These structural checks avoid relying on a hardware-specific timing threshold.
