# Unum

**Your one and only agent.**

A personal AI assistant. Unum runs JavaScript in disposable child processes; shell and local file operations require an environment you connect.

Design document: https://notes.winetree94.com/doc/agent-ai-UXkZppJtfh

## Private accounts for trusted users only

**Do not offer this as a public service.** Use a private network and HTTPS.
All users must be trusted. Processes, network access, computing resources and
browser infrastructure are shared. No per-user quotas or hostile-tenant
security boundary are provided. An administrator can issue a reset code and
therefore must be trusted with account recovery. Never give users shell access
to the server host, its databases, or other users' environment directories.

* Setup creates the first administrator. Password sign-in requires an email
  address (ASCII, case-insensitive) and password. Email is an identifier, not
  proof of mailbox ownership. No public signup or outbound mail is required.
* Existing installations retain their original data, credentials and sessions.
  Set `CORE_INITIAL_EMAIL` before the first upgrade to identify the original
  account; otherwise sign in as `admin@localhost.invalid` with the old password
  and edit the email under Settings → Account. Update clients together with the
  server. Account IDs are stable across email changes. Previously unscoped
  local device permissions require fresh local consent.
* Settings → Administrator → User management is available only to administrators. They can
  create local accounts (password or mixed mode), rename, change roles,
  disable or reactivate other accounts, sign out
  sessions, or issue a single-use password reset code (expires in 15 minutes).
  Reset and password-change actions require an existing local password.
  OIDC-only accounts cannot acquire a password through recovery. The directory
  reports `has_password` and `has_oidc` independently of the current session.
  Share codes privately. Role/status changes revoke sessions. No account
  deletion, impersonation endpoint, shared projects or shared API providers.
* Each account configures its own model/API connections, Vault, projects,
  files, environments, MCP servers, browser state, notes, skills, capsules and
  schedules. Global means within the signed-in account. New users have no
  environment; install and pair envd yourself if you want shell access.
* On a fresh server with OIDC enabled (`mixed` or `oidc`), sign in with OIDC
  and enter the server setup code. The first person to finish both steps gets
  the administrator account. The verified email and optional name come from
  the ID token; no subject configuration, email entry or password is required.
  A login alone does not claim the server. In password mode, enter the setup
  code and register directly with email and password. Existing servers never
  reopen signup for administrators. Legacy OIDC deployments should retain a
  valid administrator OIDC session during upgrade so the binding can migrate.
  Never switch a password-only installation to OIDC-only without a linked admin.
  In mixed or OIDC mode, `CORE_OIDC_AUTO_SIGNUP=true` allows a new subject
  to create a **User** at first sign-in after setup. Default: `false`.
  Restrict application access at the IdP to trusted users before enabling it.
  The provider must return `email` and boolean `email_verified: true` in the
  signed ID token. Unum requests `email` and `profile`; `name` is optional.
  Existing emails never link accounts. Later sign-ins use issuer + subject,
  not the email claim, and do not overwrite local profiles or roles. Turning
  signup off does not revoke existing accounts. Disable a user in Unum for
  immediate session revocation; IdP changes alone do not end active sessions.
  OIDC-only mode rejects password sign-in and recovery.
* The server has one API router, one scheduler, and one connection pool for
  each of Core, Vault and Env Hub. Creating an account writes directory and
  audit records, not databases, PostgreSQL schemas, workers or directories.
  An opaque session token resolves to an active account. Requests and jobs use
  owner-scoped handles to the same managers. A deployment keeps the existing
  three databases and object store. Preserve legacy file paths as well as new
  owner-prefixed objects on restore. Upgrade with all three stores available;
  SQLx applies each store's migrations before the API starts.

### Recover an unbound legacy OIDC administrator

New servers use regular setup, never this command. When upgrading an old
single-user server, keep the original issuer and client configuration.
A unique identity from retained administrator sessions is migrated at startup.
If no session remains, **do not reset setup or enable public signup**.

1. Stop the server. Verify the original issuer, client and exact client-specific
   `sub` against the IdP or the previous deployment's trusted records. Never
   use an email, a display name or a subject supplied by a login applicant.
   Without a saved session the operator is the only source of this proof.
2. With the original OIDC and Core DB configuration, run
   `unum-server --restore-legacy-oidc-admin` once, supplying that subject as a
   single line on standard input. The command applies pending Core migrations
   but starts no HTTP listener, scheduler, Vault or environment service.
3. Start normally and verify OIDC login. The command only links the active,
   unbound original administrator, never replaces an identity, and rejects
   conflicts with saved sessions. It revokes the original account's sessions
   and reset codes and records the recovery in the audit log.

## Server release workflow

A successful push to `main` publishes commit-specific GHCR images and attaches
`server-release` to the Unum CI run for 14 days. To prepare a release, run
**Actions → Prepare Unum release → Run workflow** on `main`. Leave both inputs
blank for the latest eligible main build. To pin a build, enter its numeric
`run_id`. If the build is behind main, the workflow stops before creating a
draft. Review the comparison in the run summary and either wait for CI or
rerun with the displayed `run_id` and full build SHA in `approve_sha`.
The workflow verifies the commit and checksums. Review and publish the draft
in GitHub Releases; creating a draft alone does not change versions or `latest`.

Every main build tries macOS. If GitHub explicitly reports that no hosted Mac
runner acquired the job, the CI run can still appear red. Release preparation
accepts that run only when every required non-Mac job passed, no Mac step ran,
and the hosted-runner failure annotation is confirmed. A failed test, a cancelled
workflow or missing evidence is not eligible. No exception commit is needed.
The draft summary identifies a deferred Mac check. Publishing still attempts
Apple builds alongside the other platforms. If capacity is unavailable, retry
only the missing client against the **published tag**, never a newer main:

```sh
gh workflow run clients.yml --ref "$TAG" -f platform=darwin-arm64
# For a missing iOS IPA, use platform=ios separately.
```

The Mac package build runs the runner checks before packaging. The existing
attachment workflow verifies the tag and updates the same release, checksums
and signed index. Do not republish the release or replace an existing binary.

The draft contains the verified Compose and Kubernetes archives, `release.json`
and `SHA256SUMS`. Publishing starts **Unum release clients** on that tag.
Windows, Linux and macOS packages each include an independent standalone envd
archive. Android signing does not wait for iOS. The server release and image
promotion never wait for a platform runner. The GitHub release must allow new
assets after publication. Each platform serializes its upload, checks the
current release and refreshes the signed index and checksums. During this
short non-atomic update, wait for the upload job to finish before verifying.
Only the two index files can be replaced. Never replace a published binary.

For an interrupted job, prefer re-running the failed jobs with the original
artifacts. For a missing platform, dispatch **Unum release clients** with the
published tag as the ref and select its platform. If a partial upload left an
inconsistent manifest or conflicting bytes, stop for operator review. Homebrew
refreshes the cask after macOS and the formula after both Linux builds arrive.
The client workflow is independent of the next-version push and newer main CI.

Publishing the latest stable release advances the patch and Android build
number on `main` (e.g. `0.1.1+2` → `0.1.2+3`). The bot updates `Cargo.toml`,
`Cargo.lock` and `app/pubspec.yaml`, then dispatches CI for that exact main
commit because GitHub suppresses workflows on token-authenticated pushes.
Newer main pushes still supersede this build. Prereleases and branches already
on another version are not advanced. To retry after a concurrent push or
failed dispatch, run **Prepare next Unum version** on `main`. For a minor or
major release, set the desired version in both manifests and refresh the lockfile
before building; keep the Android build number greater than the published one.

### Optional external services

No extra Connect variables, secret volumes or writable container paths are
required for a normal server installation. The last step of first-run setup
proposes **Unum Connect** and **Mobile notifications** independently. Neither
is activated until the administrator finishes setup. Both can be turned off;
clients that omit the selection leave both off. Installing an update alone
never opts an existing server in.

A directly signed-in administrator can change both switches in **Settings →
Server administration → External services**. The provider defaults to
`https://connect.unum.tinyrack.net`. Only use a trusted, compatible HTTPS
origin. Changing it retires the old identity, invalidates outstanding QR
codes and clears old delivery and relay registrations locally. It does not
transfer consent or credentials: both switches turn off. No requests go to
the new provider until a feature is explicitly enabled. Pair devices and opt
phones in again after changing providers. An independent gateway needs its
own authorization to deliver notifications to the installed mobile builds.

Keep the existing primary and Vault databases and original Vault key together
when restoring external deployments. System protection keys are sealed in a
separate Vault table, never listed as user secrets. Missing or damaged
key material is not repaired by silently replacing the server identity.
Explicit legacy Connect environment configuration remains operator-managed
and takes precedence over interactive settings.

### Optional Connect release capabilities

The server includes the official origin and notification capability by
default; neither implies runtime consent. A distributor may override the
build default with `UNUM_CONNECT_ORIGIN` or disable notification support
with `UNUM_CONNECT_PUSH=0`. Official mobile builds use the following
GitHub Actions settings. Keep them consistent across CI and release builds.

- `UNUM_ANDROID_FCM=1`: build `githubFcm` instead of `github`. Supply only the
  Android Firebase client JSON as the `UNUM_FIREBASE_ANDROID_CLIENT_JSON`
  Actions secret. The build requires `unum-connect-production` and one matching
  `net.tinyrack.unum` client. Four public resource values ship in the APK;
  the raw document is not packaged. Missing or invalid configuration fails the
  opted-in build rather than silently publishing a non-FCM APK.
- `UNUM_IOS_APNS=1`: opt into APNs at build and packaging time. The IPA is
  still unsigned and needs appropriate signing and provisioning.

Enable each provider only when its central gateway is ready. Never put provider
sending credentials in these workflows, client configuration, or artifacts.

### Desktop installation and updates

- Apple Silicon macOS: `brew install --cask tinyrack-net/tap/unum`
- Linux x86_64 or ARM64 with GTK 3: `brew install --formula tinyrack-net/tap/unum`

Use `brew upgrade --cask unum` or `brew upgrade --formula unum` for these installations.
The tap workflow consumes the latest stable release, not a separate build. Debian installations
are also externally managed. Only GitHub release builds opt in with `--dart-define=UNUM_DISTRIBUTION=github`.
Direct AppImage, macOS app and Windows setup/portable builds check GitHub at startup
and every six hours, including while running in the tray. Manual, automatic and remote checks
select the newest stable version with an uploaded package for the exact platform, architecture
and installation type. A server-only release does not hide an earlier client update. If no
matching package is newer than the installed version, there is no update.
Settings → About offers a manual check and, on [key-provisioned desktop builds](scripts/release/update-signing.md),
automatic installation and restart. Automatic installation defaults **off**. Windows
Setup can opt in on first install; a saved app preference takes precedence.

On the final page of interactive Windows Setup, **Launch Unum** is checked by
default. Clear it to finish without opening the app. Setup skips this launch for
silent installs and in-app updates. For both Setup and portable installations,
a native Windows updater replaces the PowerShell script and handles the restart.
In-app updates preserve your automatic update preference.

On those desktops, signed-in sessions on the same account can always request the
latest stable update from Settings → Account → Signed-in devices. This is independent
of automatic installation and does not require shell access. There is no remote
permission toggle. Only online apps are addressable. Connected environments can also offer a shortcut
when a single desktop reports hosting them. WSL targets the Windows host, not a
second installation. Standalone envd is not updated.
The server queues a fixed request, not a URL or command. Refresh the device list
to check progress and the running version after reconnection.

Unattended updates require the signed release index in addition to GitHub size and
SHA-256 checks. Manual updates still trust GitHub and the release publisher.
Automatic and remotely requested installs wait until Unum has seen no input for
30 seconds and no known conversation or device work is in progress.
This does not guarantee that all external work has stopped. Desktop updates interrupt the local envd connection, not the server. Keep personal files
outside portable bundles. GitHub Android builds check every 12 hours when active.

Android uses `--flavor github` for the direct APK. The system requires installation consent;
if prompted to allow this source, return to About and check again. Use `--flavor play` without
the distribution define for store builds: no APK installer code, file provider or install permission.
Web, iOS, debug, default and store builds do not check GitHub. Versions before 0.1.1 require a manual upgrade.

### Mobile downloads

- Android: `unum-<version>-android-universal.apk` is signed for direct installation
  on ARMv7, ARM64 and x86-64. Keep the signing identity stable for upgrades.
- iOS: `unum-<version>-ios-unsigned.ipa` is an unsigned device build, not a
  directly installable app. It requires a valid iOS signing identity and a
  provisioning profile covering the device. The macOS Developer ID certificate
  cannot be used for this. Neither build is submitted to a store.

### Desktop client (Linux, Windows and Apple Silicon macOS)

Connect to a server URL and sign in. The desktop app does not host a server,
database or browser service. Run the server separately with Docker Compose
or Kubernetes. Browser automation uses the server's dedicated Chrome service
on a private network. Do not publish CDP. Signing out disconnects the local
environment; closing the client does not stop server-side jobs.

On Windows, **Use this computer** also offers registered WSL distributions
as separate Linux environments. New distributions default on. Turn individual
ones off in **Settings → This device**. This controls direct connections, not
OS isolation: the Windows shell can still invoke WSL. Discovery and pairing do
not start a distribution. Browsing a folder or running an operation can start
it as its default user. Windows hosts each relay; nothing is installed in the
guest and Unum never shuts down the distribution. Requires a recent WSL with
`--distribution-id` support, /bin/sh, find, stat and standard Linux utilities.

### Standalone envd and desktop reuse

The release contains `envd-<version>-<os>-<arch>` for Linux and Windows
(`amd64` and `arm64`) and Apple Silicon Macs (`darwin-arm64` only).
Verify the checksum,
extract the `.tar.gz` or Windows `.zip`, and run `envd --help`. The standalone
binaries are not yet code-signed or notarized. Pair only with your own server
and only when you intend to grant full shell access as the current OS user.

Desktop CI packages the matching envd artifact with each native client.

## Layout

```text
crates/
  proto/     wire types shared by every component
  core/      unum-server: client gateway, agent loop and module wiring
  runtime/   JavaScript worker (one QuickJS process per run)
  vault/     private sealed domain and trusted connector implementations
  env-hub/   envd pairing and operation relay
  browser-hub/ private CDP sessions on a dedicated service
  envd/      user-installed or desktop-bundled environment daemon
app/         Flutter client (tinyrack_ui), mobile and desktop
deploy/      Dockerfile and compose stack for local development
scripts/     smoke tests
```

```text
Flutter app ──ws/REST──► unum-server ◄──ws── envd (desktop or standalone)
                           ├─► Chromium via private CDP (optional)
                           └─► LLM API
```

* One process hosts core, environments, Vault and browser sessions. Each server-side script
  runs in a disposable child of the same binary (`unum-server runtime`), using
  plain JavaScript. Process separation contains engine crashes, not OS access.
  The parent limits time and message size and authorizes host calls. QuickJS
  also limits memory, stack and execution time. Only approved host calls are
  available; no shell, native modules, filesystem or sockets are exposed.
* A single server uses three PostgreSQL databases with distinct login roles:
  Core, Env Hub and Vault. [Deployment options](#install) differ in where
  PostgreSQL runs and where objects and encryption keys live.
* No container runtime socket is needed. Only the server's browser module
  drives Chromium. `BROWSER_BACKEND=disabled` ignores any CDP URL;
  `BROWSER_BACKEND=cdp` requires `BROWSER_CDP_URL`.
  If the mode is absent, a configured URL still selects CDP, otherwise off.
  No automatic fallback. Cookies and origin-local storage follow the site, not
  the browser. Only select trusted endpoints: they receive saved site data.
  Operators control network access. Unum does not filter private networks or
  loopback during normal browsing.
  Compose defaults to isolated Chromium at http://browser:9222; see
  [browser modes](deploy/browser/README.md) to disable or replace it. Never publish this unauthenticated port.
  `browser_tabs` lists profiles with their descriptions, and live tabs. Every
  other call must pass a profile ID as `profile`; there is no default, even
  when only one exists, and names are not accepted. `tab` defaults to `main`.
  The system prompt lists the ID, name and description of each profile so the
  agent can choose. `browser_open` creates
  the named tab, `browser_close` closes it. A chat can have 12 live tabs.
  Tabs in the same chat and profile share a disposable browser context:
  cookies and same-origin local storage update live, while navigation,
  session storage and element refs belong to each tab. This is not a security
  sandbox. Use a different profile for a different account. Separate chats
  restore saved site data, not a live cookie jar; concurrent saves to the
  same site and profile can replace each other.

  In Settings → Browser, the owner can create, describe, rename or delete
  profiles. The description says when to use the profile. A new account gets
  one ordinary profile; every profile can be deleted and none is recreated.
  New profiles start empty. Site data, Vault connections and open tabs belong
  to the profile ID, so a profile can be renamed at any time. Connecting a
  login requires confirmation. Disconnecting it requires a new approval to
  reconnect, but does not sign out of the site or clear cookies. Deleting a
  profile closes its tabs and removes its site data and connections. Neither
  operation deletes the login in Vault.

  In Settings → Browser, choose a profile and open a new tab. This does not
  require developer diagnostics or agent tool permissions. The authenticated
  owner socket controls a separate disposable context. Closing the viewer,
  disconnecting, revoking the session or leaving it idle for ten minutes ends
  control. Site data is saved to that profile, so later sessions can reuse
  sign-ins, not the owner's permissions. Concurrent saves have the same
  limitations as separate chats. Only standalone tabs can opt into service
  worker interception for the tab; this is not a persistent site permission.

  During owner control, addresses and redirects may use HTTP(S) without
  embedded credentials. The address bar shows the origin, not the full URL.
  After a blocked navigation, the owner can take control and enter an address
  even on a blank or error page. The blocked destination is not retried.
  Queued popup links show only the destination origin in the sealed viewer.
  Opening a link replaces the current page; there is no new window or opener.

  Only compact chat cards poll previews. Open viewers subscribe to sealed,
  read-only frames. Browser Hub uses screencast changes to trigger checked
  captures, not buffered pixels from an unidentified document. Slow viewers
  skip to the latest picture. Take control ends observation and opens a private handoff
  request. Closing that viewer keeps the agent locked out of this tab; hand
  back explicitly. Dismissing the request discards the tab. Blank and error pages cannot
  be returned to the agent. Sealed observation allows more content than
  card previews but still withholds protected documents. `browser_screenshot` with `model:true` follows
  the `browser_share` permission and shares a capture through Files; private input and common
  sensitive widgets block capture, but arbitrary rendered pixels may still
  contain personal information. `browser_upload` accepts a published Files ID;
  `browser_download` publishes a same-origin HTTP(S) link to agent-readable
  Files using the current tab's browser-managed authentication. Both follow
  their own permissions and use the Files limit (32 MiB). Transfers use an
  isolated script world, bounded chunks and no host paths. Downloads reject
  redirects and check the decoded size even without a Content-Length. Browser
  Hub rejects literal echoes of known sign-in values and applicable cookies;
  this can reject legitimate files and cannot detect transformed secrets or
  arbitrary private content. Only approve files you trust and intend to share.
  `browser_popup` opens queued links without opener state.
  A JavaScript alert, confirmation, prompt or before-unload dialog interrupts a
  page operation. The tool reports `interrupted` instead of a stale page or a
  successful action. Even a dismissed alert does not establish what happened.
  Do not replay the action. `browser_dialog({profile, tab?})` reports `pending`
  and `dialog` (null or an opaque `id`, `kind` and untrusted `origin`). It never
  shows the message or prompt value. In a foreground chat, `action: "accept"`
  or `"dismiss"` requires that exact `id`. Responses follow the same permission
  path as clicks. Under **Allow**, no extra confirmation is requested unless
  a rule requires one. This authorizes the requested response; it never means
  the browser automatically accepts every dialog.
  The agent cannot accept prompts or send dialog text; `browser_request_help`
  gives the owner private control. Check the page again after control returns.
  The dialog tool is not available to code, capsules, delegates or schedules.

  `browser_blockers` reads visible blocking layers and their actionable controls.
  `browser_resolve` takes one current layer ID and button ref. These tools inherit
  snapshot and click rules respectively until configured separately. A global
  mode supplies defaults; exact rules beat wildcards within a policy. Each
  agent's own rules override global decisions, subject to the delegation boundary.
  `browser_wait` accepts `clear: true` along with text conditions. A wait never
  clicks. For unattended refreshes, specify exact modal rules in the declared
  browser scope; a dismissal reports an error and discards partial data.
  Never treat a label like OK as evidence that an action is harmless.

  URL keywords do not determine consent. **Allow**
  can run browser operations without confirmation, including ones that may
  send data or pay. Settings → Permissions can set each to allow, ask or deny:
  clicks (including links), choosing options (`browser_select`, which follows the
  click rule until it has its own), typing, keys, Back, popups, uploads, downloads,
  model screenshots (`browser_share`), site access (`browser_site`), each
  explicit `browser_open` address (`browser_action_url`) and first use of a
  Vault login in a profile (`browser_link`). A site grant covers one task,
  profile and origin, not actions. When both checks ask, one prompt covers
  site access and one navigation. Either denial blocks the open. The hub
  checks the document, control, declared destination and keyboard focus as
  applicable. Intercepted document requests outside the operation's origins
  are blocked. Intercepted document POSTs require a
  declared POST destination, are single-use, and cannot follow a redirect.
  GET forms with changing action URLs, some scripted controls requiring trusted
  mouse events, or service-worker-dependent sites may not work. A changed target can require starting
  over. These checks are not a network or transaction boundary. A page can
  initiate requests, popups, autosave or payment on load, scroll, input or
  other events. Scripts, service workers, hidden application state and races
  can change the outcome. Declining prevents dispatch of that pending action;
  it cannot cancel other page activity or undo a dispatched action. Check the
  site before retrying after any timeout or error. Only use trusted sites.

  Closing one tab leaves its siblings open. The disposable context ends
  when its last tab closes or the browser connection is lost.
  Cookies and local storage persist across sessions, sealed separately from
  the credentials shown in Vault. Settings → Browser → Reset browser data
  can clear one profile across all chats and direct viewers, optionally
  unlinking its Vault logins without deleting credentials or the profile.
  `POST /api/browser/profiles/{name}/reset` takes `{"unlink":false}` to keep
  links or `{"unlink":true}` to remove them. The `default` profile includes
  legacy site data. `POST /api/browser/reset` still closes all of the current
  account's browser sessions and clears site data while keeping login links. Runtime scripts have no direct CDP or page execution
  access. Code declaring `browser_snapshot` can use `await browser.document({profile})`
  (in agent-invoked capsules: `await ctx.browser.document({profile: alias})`) to explore a detached projection in
  QuickJS. `await browser.open({profile,tab,url})` and `browser.page({profile,tab})`
  bind a tab for document(), snapshot(), waitFor(selector), click(), type(), press(),
  select(), fillSecret() and close(). Calls retain their individual tool requirements;
  the page is not an authority. Only Browser Hub reads Chromium's DOM snapshot.
  For a missing layout parent with rendered descendants a fixed isolated-world
  style predicate can confirm a public `display:contents` wrapper. No script or
  markup is accepted from callers. The numbered outline and detached projection
  use the same sanitized rows; accessibility keeps independent labels and shared refs. It retains structural
  attributes, sanitized HTTP(S) links and form controls, not field values
  (except the selected labels of a native `<select>`),
  subframes by default or private input. All projected elements share stable `.ref` numbers
  with the accessibility view; pass them to browser tools for real actions.
  `browser_select({ref, value})` chooses an enabled option of a native `<select>`
  by its exact label or value and dispatches `input` and `change`; the approval
  covers that option. `browser_wait({text?, gone?, timeout_ms?})` reads the page
  until its text matches (10 s by default, capped by the server browser wait setting), following the
  `browser_snapshot` permission. The result starts with `Matched: true` or
  `Matched: false`. It releases the tab between checks, so the live viewer keeps
  working; stopping the turn, closing the tab or taking control ends the wait.
  Page views show `selected: "label"` after a native select, never the value of
  another field or of a private, one-time-code or payment-card select.
  Browser tools stay in the catalog. Opening or closing a page does not change
  the system prompt or the tool schemas sent to the model. `browser_snapshot` with `format: "dom"` shows parent
  refs and structural attributes without running code. A returned document serializes as a list of nodes (parent
  indexes are not refs); a returned element includes its text, attributes and ref.
  Calling `.click()` or assigning a projected control's `.value` throws locally.
  Navigation invalidates the previous document's numbers. No DOM-specific prefix limits apply. Oversize
  projections fail under the standard code tool and worker budgets. This is not a guarantee of pixel
  visibility or a general secret detector. Treat rendered text as untrusted
  private data. The LinkeDOM bundle is pinned and built offline into the server
  (regeneration instructions in `crates/runtime/dom/build.mjs`).
* Compose requires Linux user namespaces and a Chromium-compatible seccomp
  profile (BROWSER_SECCOMP_PROFILE, bundled under deploy/security/). Keep Chromium sandboxing enabled. Restrict browser
  egress to public sites using host or cluster firewall policies.
* Each envd connects out to the server. Its pairing token is not a user session.
  Anything accessible to its OS account can be read or changed by the agent.
* Vault seals credentials with AES-256-GCM. The agent gets metadata and can
  request authorized operations, not raw credentials. Only the browser module
  receives the capability to fill a sign-in and save site state.

### Vault suggestions and destination permissions

`origins` is an ordered, optional list of related addresses for discovery only.
Creating, reordering or clearing suggestions does not grant or withdraw consent.
Existing entries are backfilled from the old address, excluding browser state.
Metadata-only updates keep sealed fields, credential IDs and account bindings intact.
Protocol registration keys are private; they are never copied from suggestion edits.

Capsules may declare credential aliases with `kind`, `title`, optional `fields` and
`origins`. A network grant does not confer credential access. Only the owner binds
a Vault ID and authorizes destinations separately in `bound_origins`. Editing source suggestions
never expands the binding. Browser sign-ins retain site-specific consent, OAuth
retains issuer and resource checks, and TLS sockets require explicit approval.
An MCP token connection can reference an existing API token by ID; disconnecting
or rotating the connection does not delete or replace that shared Vault entry.

### Fetch authorization and migration

Fetch scopes and Vault permissions are separate. `runtime_run` declares `fetch` URL
scopes plus `credentials` mapping aliases to Vault IDs. Declaring either does not
attach any secret. The old singular `origin` and fetch `credential` options are rejected, not
translated. Update scripts and clients before use. Capsule aliases come from the owner's
bindings. Never trust remote responses to keep the transmitted value private.

```js
const key = vault.ref("service", "token");
const headers = new Headers();
headers.set("Authorization", vault.compose`Bearer ${key}`);
const r = await fetch(new Request("https://example.org/api/feed", {headers}));
return {status: r.status, text: await r.text()};
```

The worker handles references, not decrypted fields. The transport resolves only
explicit references at send time, after approval and HTTPS origin/resource checks.
Use `vault.json` or `vault.form` for structured secret bodies. Ordinary string
interpolation is not a secret operation. Redirects default to manual; `follow`
rechecks same-origin GET/HEAD destinations within the grant (maximum ten hops).

### Fresh installations

Start with fresh databases and an empty object store. The server does not import old
JSON files or convert previous settings. Keep independent backups before switching.

## Environments

Every installation starts without an execution environment. Chat, the JavaScript
runtime, remote MCP services and the browser do not require one. Connect a
computer for shell access, local files, projects or environment-hosted MCP.

### Shell text encoding

Windows envd checks the standard PowerShell 7 location and its own PATH on first
use. It caches a working PowerShell 7+ or falls back to Windows PowerShell 5.1.
Only the version probe is retried, never the requested command. Restart envd to
refresh detection. Commands run without profiles and use UTF-8 for standard
streams and native pipelines. On 5.1, Get-Content, Set-Content, Add-Content and Out-File
default to UTF-8 (5.1 writes a BOM); explicit `-Encoding` takes precedence.
For legacy files and programs, specify their actual encoding or select UTF-8
output in the program. envd does not guess code pages.

Native macOS and Linux shells get a UTF-8 character locale when the inherited
locale is unset, C or POSIX. Request environment overrides still take precedence.
WSL commands use the distribution's shell and locale.

### Use this computer

In desktop releases, **Use this computer** is off until you opt in locally
at sign-in or in Settings → This device. While signed in and running (including
in the tray), the app allows file changes in every folder accessible to your OS
account and command execution as that account. Turning it off stops the local
daemon and keeps its pairing. The choice is separate for each server.

### Connect another computer or server

1. Install the [standalone envd](#standalone-envd-and-desktop-reuse) on the target.
2. Register an environment in **Settings → Environments**. Use the issued name
   and one-time display of the pairing token to configure envd locally.
3. Set `ENVD_HUB_URL` (use `wss://` for a remote server), `ENVD_NAME` and
   `ENVD_TOKEN` in the process environment and start `envd`. Check that the
   environment shows as connected before choosing a project folder.

Stop standalone envd to withdraw access locally. Unlinking revokes the pairing,
not the process. You own provisioning, isolation, restarts, backups, resets and
removal. No environment lifecycle or snapshot tools are available.

### MCP services in environments

**Settings → MCP** lists internet services and the stdio (or local HTTP)
servers of every connected environment in one list. **Add server** asks where
the service runs (the internet or an environment), then accepts a pasted
address, command line (leading `NAME=value` words become variables) or
`mcpServers` JSON. A pasted document offers each entry; same-name entries are
replaced. For example (replace the executable with one installed in the target
environment):

```json
{
  "mcpServers": {
    "reports": {
      "command": "reports-mcp",
      "args": ["--stdio"],
      "env": {"API_KEY": "${env:REPORTS_KEY}"}
    }
  }
}
```

Connecting an environment already grants full control of it, so any signed-in
client can add, edit, turn off or remove its servers through the server
(`GET/PATCH /api/envs/{name}/mcp`); no further consent on the device is asked.
envd owns the file and applies each change: changed servers are started as your
OS user and must list their tools before the file is written (**Save anyway**
keeps a failing entry), and unchanged servers keep running. Trust the program
and its tool descriptions and results: they can expose private data. Use an
executable, not a shell command line. Optional fields include `cwd` and
`enabled`. Native environments also accept Streamable HTTP
(`{"url":"http://localhost:8000/mcp"}`); WSL supports commands only. An
environment that is off or disconnected keeps its last list, read-only. An
older envd shows its tools without settings until it is updated.

Code mode uses the same disposable worker and catalog. Inline programs and each
capsule tool declare an exact `calls` list. Use `await tools.call(name, args)` (in a
capsule: `ctx.tools.call`) or `tools.search(filters)`. The parent checks each target,
including project defaults, approvals and delegated restrictions. Nested results
stay out of model history unless the program returns or logs them. Calls execute
serially and are not transactional. By default a run allows 256 searches/calls across up to
four capsule levels; cycles are rejected. Tool arguments are bounded at 256 KiB,
responses at 8 MiB each and 64 MiB in aggregate. Each of four worker slots
allows 256 MiB of QuickJS allocations (not a process RSS cap), 2 MiB stack,
30 s active time excluding host waits, 16 MiB IPC control messages and 4 MiB serialized
JS output. Live exchanges have a 600 s deadline. Capsule views, schedules and
refreshes use the same loop and limits; only their permissions differ. Dry runs consume only `tool_results`
queues and cannot request live access.

Worker stream pulls and authorized file reads carry raw bytes from Core to
QuickJS in versioned binary frames (up to 96 KiB payload each). The worker
checks the originating request, stream, part order and cumulative read length.
EOF and cancellation are explicit; a broken pipe does not complete a proposal.
Worker uploads and file sinks use the reverse binary direction with a bounded
queue and explicit Finish, never treating a worker disconnect as EOF. Direct
`save_to` streams to an attachment; inline tools and previews remain separate.
Declare the output name in `write` and use `await files.save(name, r.body)` or
`await r.body.pipeTo((await files.create(name)).writable)`. Declare an input
attachment ID in `read` for `await files.open(id)`. A File can be appended to
FormData or passed as `body: file.stream(), duplex: 'half'`. Signed uploads
require a buffered text body. An interrupted write is never replayed.

Administrator → Resource management shows the server's active limits and a catalog
of non-editable boundaries. SQL and file/fetch operation counts have no separate cap
by default. Zero disables only the corresponding optional counter or SQL timer;
active execution, worker memory and live deadlines remain. Existing saved overrides
are retained. Network first-response and connect defaults are 20 s and 5 s.
Streaming bodies have separate 30 s read/write idle timers. A browser cursor
expires after 120 s without a pull. The optional total transfer timer defaults
to zero (off); explicit caller deadlines and the worker wall limit still apply.
Normal progress does not spend the idle budget; waiting for guest demand is not
an upstream stall. The direct buffered tool retains its short request deadline. Worker fetch
responses have a pull-based ReadableStream body by default (including installed
tools and `server.js`). The direct model tool still has a 2 MiB inline result
budget. Streaming an upstream body does not stream the local API return value.

```js
const r = await fetch(url);
let bytes = 0;
if (r.body) {
  for await (const chunk of r.body) bytes += chunk.byteLength;
}
return {status: r.status, bytes};
```

Use `body.getReader()` or async iteration. Breaking the loop cancels the
response. Cancel an unused body explicitly. The worker holds up to eight open
streams by default (`fetchStreams`); this protects sockets, not total bytes.
Each request uses one data call irrespective of chunk count. An explicit transfer deadline
covers redirects and consumption. `text()`, `json()`, `bytes()` and `arrayBuffer()`
still allocate a complete result; use `TextDecoder` with `{stream:true}` on each
chunk and a final `decode()` for incremental UTF-8. Clone a Response before use; a slow branch can queue unread data.
Catch GET/HEAD transport failures around both the fetch and the body read.
`FETCH_CONNECT_FAILED`, `FETCH_TRANSPORT`, `FETCH_READ_INTERRUPTED` and
`FETCH_TIMEOUT` distinguish connection, request, interrupted response and
request timeout. A streaming timeout is reported at `receive_body`. HTTP error
statuses still resolve to Response. Catching a read failure allows the next
independent operation; it does not retry the failed one. Denials, Vault filtering,
resource enforcement and ambiguous writes are not catchable transport failures.

The isolated browser bridge pulls authorized GET and local API bodies in
bounded chunks. Local API bodies are spooled privately before commit; delivery
failure never authorizes a POST retry. Legacy non-stream clients, captures,
`unum.call` and the direct tool have separate inline budgets.

Capsule source maps and inline modules share a 2 MiB source budget including paths
and entry overhead. Source review, transfer and storage budgets are independent.

The system prompt describes environments without embedding live device lists or
clock readings. `device_list` reports online clients and allowed capabilities;
`time_now` accepts an optional IANA `timezone` (default UTC).

Direct `env_list` calls omit `mcp_tools` unless `include_mcp_tools` is `true`.
Runtime and capsule calls retain the full listing by default; pass
`include_mcp_tools: false` to omit the per-server tool names.

`GET /api/settings/policy/tools` lists every permission key with its wildcard
group and effective global decision, built from the agent's own tool definitions.
It includes tools that are currently unavailable. Rules for MCP servers in
environments share one entry, `env_service:*`, because their exact keys change
on every reconnect. Agent profile limits are not applied.

Enabled MCP services, skills and capsules are **global**, including in projects.
The same core schemas are offered in global and project chats under the same policy.
Project instructions, paths and skills follow the common prompt by default. Settings >
Developer options > Prompts > System prompts edits, reorders, disables or adds these texts for every agent of the
account (`GET`/`PUT /api/prompts`); built-in templates live in `crates/core/src/prompts.rs`.
Turning Developer options off there asks first, then discards all edits and added prompts
of the account on every device (`DELETE /api/prompts`). Signing out, an expired session,
a restart or changing servers keeps them.
The other groups there show, read-only, the remaining texts Unum sends to models:
compaction, goals, continuation, background work and attachments (`prompts/reference.rs`).
Custom instructions always come last. Each agent uses either the account's global
instructions or its own text, never both (`global_instructions` and each agent's
`inherit_instructions` in `GET`/`PUT /api/agents`). The system prompt names
the current agent, its role and its instruction source; `agent_read` reports all agents and
the text each one follows. `instructions_write` edits the global text or the own text of an
agent that uses it, and never changes which one an agent uses. Any agent may edit
any such text whose `agent_edit` switch is on, subject to tool permissions (`agent_read` follows
rules saved for the former `instructions_read`). Scheduled and delegated runs never get
these tools. The global text has no on/off switch: clear it, or let an agent use its own.
Editing a text never changes tools,
permissions or approvals, and a save applies from the next user message. The
prompt and advertised tools stay fixed during a turn. Live namespaces, including
MCP servers and capsule tools, are discoverable via `tool_search({})`, not
embedded in the prompt. `subagent_list({targets:true})` lists delegation targets.
`tool_search` returns names and schemas, and `tool_execute` accepts an exact
name and argument object without a prior search. The catalog is rebuilt from
available tools and policy each generation. The underlying tool, not the
wrapper, determines approvals, execution and history labels. Local MCP
`envmcp__` names and descriptions identify where a tool
runs. A project adds instructions and skills and defaults shell and file operations to
its folder. Explicit environment targets override that default; other hosts never
inherit the project path. Runtime, notes and scheduling tools remain global. Service policies and approvals
still apply. Launch settings, including variable values, pass through the
server to the clients that edit them. Prefer `${env:NAME}` references to
literal secrets.

envd stores the settings as plain JSON: `unum/envd/mcp.json` under
`$XDG_CONFIG_HOME` (default `~/.config`; `%APPDATA%` on Windows), or the
desktop application support directory under `mcp/`, scoped to the pairing.
Files are written atomically with mode 0600 in a 0700 directory. Protect them
and any backups. The catalog is separate. A whole stdio `env` value of
`${env:NAME}` reads the native process environment or the target WSL process
environment at launch. Interactive shell profiles are not sourced. Missing
variables fail the test or call. No substitution occurs in commands, arguments
or URLs. Internal `ENVD_*` names are reserved. Local settings are not stored
in Vault.

Registration and explicit tool refresh may start WSL. Reconnecting and listing
cached tools do not. The first invocation starts the registered distribution
on demand and checks the catalog. Later calls reuse that server session.
If tools change, reload them from the service page. Unum never shuts down the
distribution. Standalone envd accepts `--mcp-config <file>` (or
`ENVD_MCP_CONFIG`) and `--mcp-probe --mcp-config <file>` for local discovery.
`--mcp-config -` reads the settings from stdin once; they cannot be edited. Without a cached catalog,
standalone envd discovers tools at startup.

## Install

For Linux AMD64 or ARM64, download the Compose or Kubernetes archive and
`SHA256SUMS` from the [GitHub release](https://github.com/tinyrack-net/unum/releases).
Run `sha256sum --check --ignore-missing SHA256SUMS` in the download directory.
Confirm that the selected archive is listed as `OK`, then extract it and
follow the included README.
The server and browser images are pinned to multi-platform GHCR digests.
For a first Compose installation, run `sh init.sh` inside `unum-compose`.
The release bundle binds to loopback by default. Keep its private `.env`
across upgrades. Never set a fixed setup code in production.

### Compose from source

Use Docker Compose 2.24.4+ on Linux. For a new installation only, copy
`deploy/.env.example` to `deploy/.env`. Unlike the release bundle, the source
example binds to all interfaces. Set `UNUM_BIND=127.0.0.1` in `deploy/.env`
for local access before starting the stack. From the repository root:

```sh
docker compose -f deploy/compose.yaml build
docker compose -f deploy/compose.yaml up -d
docker compose -f deploy/compose.yaml logs core | grep 'setup code'
```

Open `http://localhost:7000` on the host. Core serves the Flutter web client.
For password setup, enter the setup code and register the administrator.
Connect a model now or choose **Set up later** and configure a default model
under **Settings → Language model**. For remote clients, expose only Core
via private HTTPS with WebSocket forwarding. Enter that server URL in the
mobile or desktop app and sign in. Each device has a separate revocable session.
Shell access requires [explicit environment pairing](#environments).

### Storage options

Run one server replica. The default Compose stack includes PostgreSQL 18.7
without a profile. It accepts peer-authenticated connections over a private
Unix socket only. On first initialization it sets up the three databases,
restricted roles and capsule broker. Keep both `postgres18-data` (database
cluster) and `server-data` (local objects and Vault key). Existing SQLite
or older PostgreSQL volumes are **not** migrated automatically. Start with
fresh volumes and retain the old data and backups separately.

For Compose, add one of these overlays after `-f deploy/compose.yaml` on
**every** command. Switching storage does not copy data.

* `-f deploy/compose.s3.yaml` moves object storage to an existing S3 bucket.
  Configure the bucket, region, AWS credentials and optional endpoint as in
  [the example](deploy/.env.example). Keep both volumes for PostgreSQL and
  the Vault key.
* `-f deploy/compose.external.yaml` uses external PostgreSQL 18.7 and S3
  with a read-only server filesystem and no server data volumes. Supply the
  same S3 settings and three separate URLs (`DATABASE_URL`, `HUB_DATABASE_URL`,
  `VAULT_DATABASE_URL`). Follow the [DBA bootstrap](deploy/kubernetes/README.md#postgresql-bootstrap)
  before startup, including installing `broker.sql` in `core`. For Compose,
  set `PG_SSLROOTCERT_PATH` to the host CA bundle and include
  `?sslmode=verify-full&sslrootcert=/run/secrets/pg_root_ca` in all three URLs.
  Set `VAULT_KEY_PATH` and `CAPSULE_DB_KEY_PATH` to independent, persistent
  files of 32 raw random bytes each, readable by UID 65532. Compose mounts
  them read-only and sets `VAULT_KEY_FILE` and `CAPSULE_DB_KEY_FILE`.

[Kubernetes](deploy/kubernetes/README.md) always requires external PostgreSQL
18.7. The default uses S3 without a PVC; `overlays/pvc` replaces only object
storage with the `core-objects` claim. Both variants use Secrets for the CA
and two independent keys. Use the Kubernetes mount paths, not the Compose paths.

### Backup and restart

Stop server writes for a consistent backup. Preserve all three databases,
including role definitions and grants needed by capsule stores, and all
objects (local volume, PVC or entire bucket, including `unum/` prefixes).
Back up the original Vault key, any capsule database key and deployment
secrets separately. Never regenerate keys for existing data. Restore matching
stores and keys together, start a single server and check sign-in, a known
file, Vault decryption, capsule access and pairings. This does not back up
files on connected computers.

On restart, unfinished turns are marked interrupted and pending approvals
cancelled. Inspect side effects before resubmitting; no action is replayed.

## Language models

Choose a provider in setup or **Settings → Language model → Add provider**:
an account sign-in, an API key, a local or self-hosted server, or Custom.
Connecting authenticates and lists the models before anything is saved; no
model ID is needed. The first connection asks for a default model. The server
owns the endpoint, protocol and authentication of a preset, so only local
presets take an address. For other vendors or changed settings use Custom and select
Chat Completions, Responses, Messages or Gemini independently of authentication
(none, Bearer or a named API key header).
Use a URL reachable from the server, not the address of
an app on the phone. For local servers, localhost refers to the container.

| Preset | Protocol | Key field |
| --- | --- | --- |
| OpenAI | Responses | Bearer |
| Anthropic | Messages | x-api-key |
| Google Gemini | generateContent | x-goog-api-key |
| OpenCode Go | Chat Completions | Bearer; session header automatic |
| OpenRouter, DeepSeek, Groq, Mistral, xAI, Ollama, LM Studio, Bifrost | Chat Completions | Bearer |

OpenCode [translates](https://opencode.ai/docs/console/harnesses/#base-urls) Chat
Completions for every text model it serves. Its embedding, decision and media
models are left out of the model list.

A checked connection is a draft: bound to the session (or setup attempt) that
made it, usable once and discarded after ten minutes. Its credential is sealed
in Vault but not listed there until the connection is saved; a restart removes
leftovers. A rejected key, an unreachable server and an endpoint without a model
list are reported separately, and a failed check or save never changes the
existing connection. If an account signed in but its models could not be read,
the draft can be checked again without another sign-in.

Settings saved before this format are converted once at startup, for all
accounts or none. Connections whose values match a preset become that preset;
others, including OpenAI over Chat Completions, become Custom with the same
behavior. Unrecognized data stops startup and is left unchanged. Older server
versions cannot read the converted settings.

Presets keep their short forms. Switch to Custom to edit request headers.
Use Insert in a header value to reference the provider API key, add a secret,
reuse a secret belonging to this connection, or insert a request variable.
For example, with automatic authentication off, set `Authorization` to
`Bearer ${API_KEY}`. For ordinary Bearer authentication just choose Bearer;
do not also add an Authorization header. API keys and secret values stay in
Vault; only the reference is shown and the value is not reinterpreted as a
template. Literal header text and extra JSON are visible in settings. Never
type credentials there. Header values also accept `$SESSION_ID` (conversation), `$RUN_ID`
(agent execution), `$MESSAGE_ID` (input batch), `$REQUEST_ID` (HTTP attempt)
and `$MODEL_ID`. Use `${SESSION_ID}` before a suffix or `$$` for a literal `$`.
For example, OpenCode Go supplies `x-opencode-session: $SESSION_ID`. Discovery
outside a conversation uses temporary IDs. Extra JSON adds top-level inference
options only; Unum owns messages, tools, model selection and streaming.

Choose None for unauthenticated servers. Editing the name or per-model settings needs
no check. Changing the endpoint can keep the saved credentials only if the address and
authentication stay the same. Custom connections can keep unchanged secrets while
replacing others. Removing the last reference to an inserted secret removes it
from the new credential set when saved. The server default is offered during setup only and sends the environment key only to the
configured endpoint. Bifrost requests an
empty gateway MCP selection so Unum owns its tools.

For normal responses Unum omits optional output limits. Anthropic Messages
requires `max_tokens`: use the output ceiling from Models API discovery (cached
per provider, endpoint and model), or look up a manually entered ID on demand.
If unavailable, use a known family ceiling or the legacy 4,096 compatibility
fallback. This is separate from the input window. Explicit smaller budgets,
such as context compaction, still apply. Provider limits are never disabled.

Settings → Language model lists the providers and one default model. New chats
start with the default model. Each chat keeps the model it last used, so
changing the default model does not change existing chats. A chat moves to the
default model only when its provider is removed.

### Agents

Settings → Agents manages profiles. Each has its own instructions, optional
model override, delegation opt-in and optional permission overrides.
Default permission: **Allow** (`auto`), **Smart** (`smart`), **Ask** (`ask`) or
**Block** (`deny`). Block denies even reads unless a rule allows them. Discovery
and dispatch wrappers only expose authorized tools. Choose **Inherit** to remove
an override. Skill access uses **Inherit**, **Read/write**, **Read only** or **Block**.
For agent calls, global mode supplies defaults and global rules refine them.
The selected agent then overrides them with its own default (`*`), group and
individual settings. Within each layer the exact key wins over the longest
matching wildcard. An explicit agent Allow can override a global Block; removing
an override restores inheritance rather than copying the current global value.
Skill resource rules form a separate read/write namespace. Disabled features,
local pairing and device consent and scheduling confirmations
are not tool rules. Owner-only requests without an agent use the global policy.
A new installation starts with one profile, Unum, selected by default and
available for delegation. New custom profiles are not delegation targets until
opted in. On upgrade, a disabled global delegation switch clears all opt-ins;
otherwise existing targets are retained or the default is opted in if none
were configured. Prior instructions and editing consent are preserved. The existing
instruction tools operate only on the current profile when explicitly enabled.

Choose an agent or override its model in the upper-right chat menu. Choosing
an agent resets the model to its configured default. Sending saves both on the
turn. A deleted profile falls back to the default on the next turn.

Both `subagent_run` and `subagent_spawn` accept an optional `agent` name or
UUID on each task. Only opted-in profiles appear in the delegation directory.
An omitted selector resolves to the default profile if eligible, otherwise
to the sole eligible profile. Multiple alternatives require an explicit choice.
Every worker uses its profile's instructions and configured model, not the
parent's temporary model override. With no targets, delegation tools disappear;
controls remain available while background work is live. Delegation intersects the effective policies of parent and worker;
a delegated worker cannot gain access its parent does not have. Restricting a file tool is not a
filesystem sandbox: also restrict shell and other write-capable tools.

The chat header's model select lists every provider's models by raw model ID with
the provider name and searches both. The next message saves the choice.
Changing providers sends the existing conversation history, including tool
results, to the new provider. If a provider's endpoint cannot list models,
enter a model ID.

Prefer provider API keys. **Settings → Language model → Add provider**
also offers experimental, unofficial Codex and Claude connections. Use only when
permitted by the provider. Anthropic prohibits third-party Claude.ai login.
For local or remote servers, open the vendor page and paste the complete
sign-in result into the masked field in that same form, never in chat.
For Codex use the localhost redirect URL even if no page loads. No inbound
port or tunnel is required. The server exchanges the result in Vault. Use
Sign in again if refresh fails. Removing a connection deletes its local
credential, not the vendor grant. See [Anthropic's authentication policy](https://code.claude.com/docs/en/legal-and-compliance)
and [Codex authentication](https://developers.openai.com/codex/auth/).

To change the Codex client version, open a saved OpenAI Codex connection
under **Settings → Language model**. Leave the field empty to follow the
server default, or enter a version such as `0.180.0` and save. No new sign-in
is needed. This value applies to model discovery and inference for that
connection only. It does not install the CLI or grant access to models outside
your account's plan.

## Capsules: views and tools

Open **Capsules** in the sidebar (Ctrl/Cmd+4). Search the grid by name or
description. Select a card to open a view, or inspect a tool-only automation.
The + button starts a new conversation for building a capsule; importing a file
does not run it. Old settings links redirect to the grid or inert management page.
A capsule can provide a view, agent tools, or both.
Each capsule shares SQL and KV across its entry points. The agent can inspect
source and preview code on synthetic data, not read live storage through source
tools. Source edits preserve private data and ID-specific rules. New code can
see existing data; restricting access later does not erase earlier copies.

Use the card menu in **Capsules** to edit presentation, duplicate, inspect source,
restore or delete a Capsule. The history keeps up to ten source versions including
the current one. Restore creates a new revision with the old title and code,
retains current SQL and KV data and keeps the same capsule ID. It is not a database
rollback. Delete removes the Capsule and its history, retaining only a reserved ID
so stale links and approvals cannot address another Capsule.

A `capsule.json` manifest may live alongside `server.js`. The same relative
backend modules can be imported by both. Tool handlers receive `ctx.storage`
and `ctx.db`; the UI backend sees the same data through `env.storage` and
`env.db`. All entries share capsule grants. Browser code receives only
what the backend exposes, not a general tool bridge. Tool calls
and web requests commit against the same version, rejecting stale updates.

Existing capsule data is not migrated. Retire old installations separately before
cutover. Do not reset server databases, account bindings or shared files.

**Export source** saves an `unum-capsule-v1` JSON document with `title` and either
`code` or `files`. **Import capsule** and duplication create fresh IDs without
runtime data, history or copied ID rules. Neither runs the imported code. Review source
for embedded private information before sharing and before opening a copy.
Sharing a file is not public hosting or a shared database.

Read the built-in `capsule-development` skill for a short platform checklist.
Use `skill_read` with its `references/storage.md` for first-run SQL, or read
only the relevant frontend, backend, debugging, permissions or example file.
The host ignores redundant classic `app.js` and `app.css` entry references;
no need to include them in your body fragment. Frontend modules use classic
scripts, not `type="module"` or import/export.

`capsule_save` and `capsule_preview` accept either a single `code` string (see the
[expense tracker](examples/pods/expenses.js)) or `files`, a path-to-text map
with `server.js` at its root. The [ledger](examples/pods/ledger) imports relative
`.js` modules outside `public/`. Assets under `public/` may be `.html`, `.css`,
`.js`, `.json` or `.txt`. `env.ASSETS.fetch(request)` reads only these assets
via GET; `/` maps to `/index.html`. The native client renders a subset of HTML
forms, not CSS or browser JavaScript. Saving files alone grants no browser access,
network access, public URL or general host tool access.

For larger projects use `capsule_read` with `{"capsule":"book","list":true}` for byte
sizes, then `path`, optional `revision`, `offset` and `limit` for a file slice
(Unicode characters; follow `next_offset`). Use `capsule_save` with `capsule`, `title`,
`revision` and `changes` instead of `files` to replace or add only the named
files. A null entry deletes that file. Unmentioned files are preserved; the
validated result is saved atomically with one history entry.

For smaller changes, pass `capsule`, `revision` and `edits` instead (title optional):
`[{"path":"public/app.css","oldText":"gap: 12px;","newText":"gap: 16px;"}]`.
Each of up to 32 literal replacements must match exactly once, in order.
No partial saves. Single-code Capsules use `view.js`. Do not combine `edits` and `changes`.

The ledger uses `export default { async fetch(request, env) { ... } }`. GET `/`
opens the form. POST `/` supplies string fields through `await request.json()`.
GET `/api/expenses` returns the total and ten most recent entries; POST to the
same path adds an entry and returns the updated summary. The handler has private
PostgreSQL (`env.db`, declared with `"database": true`), KV (`env.storage`) and optionally `env.UNUM.call()`.

`capsule_preview` starts with empty storage and no grants. Use `steps` for native
forms (initial HTML followed by HTML per submission) or `requests` **without**
`steps` for ordered `responses`. For example, alongside the ledger's `files`:

```json
{
  "requests": [
    {"method":"POST","path":"/api/expenses","body":"{\"item\":\"점심\",\"amount\":8500}","content_type":"application/json"},
    {"method":"GET","path":"/api/expenses"}
  ]
}
```

For a saved Capsule, authenticated `POST /api/capsules/{id}/http` takes JSON
`{revision,generation,request:{method,path,body?,content_type?}}` and returns
`{revision,generation,response:{status,body,content_type}}`. As in preview,
`method` is `GET` or `POST`, `path` is local (e.g. `/api/expenses`), `body` is
a string and `content_type` is `application/json` or `text/plain`. This is a
JSON envelope, not HTTP hosting. The virtual handler uses a text-only Fetch
subset, not a full browser runtime: no arbitrary request headers,
streaming, or external URL dispatch. Only successful POST responses (2xx) commit.
Non-success responses discard local changes. Before the first potentially mutating
tool call (including another capsule or a remote service), Unum atomically
consumes the submitted generation. A concurrent submission of that generation
cannot dispatch the same write. This reservation survives failures and cancellation;
external effects cannot be rolled back. Use the returned generation rather than
incrementing it locally. After a conflict, inspect the current state before resubmitting.

For the installed ledger, send a separate POST with `{"action":"setup"}` to `/`
before querying the database. Its unsaved preview uses empty KV, not installed SQL.
GET is read-only. SQL and KV commit together after generation and permission
checks. A host database error invalidates writes even if caught in JavaScript.
Finish network operations before opening a transaction. Never retry an uncertain commit.

### Debugging Capsule layouts

`capsule_capture` can use a fresh offline context on the dedicated browser.
For device rendering, opt in via **Settings → This device → Capsule
screenshots** on a supported desktop (WebView2, WKWebView or WebKitGTK).
This option defaults to off and resets on restart, sign-out or server change.
Only a temporary offscreen capsule view is captured, never the desktop.

The server prefers the initiating desktop, otherwise a single eligible online
desktop. Ambiguous choices are not offered. Approval names the selected device;
a disconnect, cancellation or opt-out stops the capture, never reroutes it.
Only public frontend files, test actions and sandbox API replies go to the
desktop, not the backend source or installed data. The feature is not a generic
`device_*` tool. Without a renderer, use `capsule_preview` for backend checks.

`capsule_capture` accepts unsaved `files`, or `capsule` and
exact `revision` with optional `changes` or `edits`. Optional `actions` run
in order in each disposable view. For example, to test a ledger submission:

```json
{"capsule":"book","revision":3,"theme":"dark","viewports":["mobile","tablet","desktop"],
 "actions":[{"click":"#add"},{"fill":"#item","value":"Lunch"},{"fill":"#amount","value":"8500"},
            {"click":"#save"},{"expectText":"#list","value":"Lunch"}]}
```

Use at most 12 steps. `select` accepts a CSS selector and an option `value`.
`expectText` matches a visible substring. The capture helper dispatches synthetic
DOM events, not physical pointer gestures. A missing, ambiguous or unsupported
target stops the sequence and reports the failing step alongside the screenshot.
Inspect `actionsOk`, `actions` and API status; a click alone does not prove success.

When Run resolves to Allow (Auto), capture runs without a
prompt, including unsaved files and temporary edits. Inherited global Allow
counts too. Run Ask requires consent for the exact revision or draft;
one approval covers the batch, not future edits. Run Block wins
even after approval. Capture never runs in scheduled,
delegated or nested code and never saves source. Each viewport renders in a
new browser-hub context or disposable desktop WebView (390×844, 768×1024 or 1440×900 CSS pixels; light mobile
by default), not a physical device. Up to six synthetic `requests` seed an
empty temporary DB/KV copied per view. Only local `/api/` GET/POST reaches the
disposable backend, up to eight calls per view. No live grants, browser state,
CDN dependencies or Vault. Offline browser controls and network filtering are defense in
depth, not a guarantee of zero egress; use synthetic inputs and trusted code.

The model receives untrusted diagnostics and, when supported, the same ordered
JPEGs attached to chat. Unlike temporary execution state, these files persist
in the chat. Geometry, console errors, warnings, visible text and HTTP status
are bounded samples after a short settle interval, not a complete interaction
test. When Chromium is unavailable, use `capsule_preview` for backend checks.

### Capsule frontend — open explicitly on web and native clients

Use the [ledger](examples/pods/ledger) as a working example. Add all three files:
`public/app.html` (body fragment), `public/app.css` and `public/app.js` (classic
script). Open the card in **Capsules** or its chat shortcut. Saving, importing, duplicating or restoring
source does not open the capsule or approve new permissions.
The same sources run in an Android WebView (AndroidX WebKit
message listener required), Windows WebView2 (recent Evergreen runtime),
macOS WKWebView or a Linux build with WebKitGTK 4.1 >= 2.38. Linux without
the optional development package and unsupported platforms keep the native
form renderer. A missing or failed browser engine must not launch a URL in the
system browser. No public
URL, package bundler or general browser API proxy.

Native clients bundle the same trusted `pod_host.js` as Flutter Web. They
load an in-memory shell, not the Unum server page. The top frame alone relays
bounded text messages to Flutter. Desktop child windows follow the viewport
below the trusted header. Native URL, permission and download policies are
defense in depth, not guaranteed network isolation.

The dedicated sandboxed frame has an opaque origin, no `allow-same-origin`,
no parent DOM or session token, and no general Unum host API. The bootstrap
receives the three entry files, additional public JS/CSS and a private message port.
Split frontend code with `<script src="./lib/expenses.js"></script>` and
`<link rel="stylesheet" href="./lib/theme.css">` in `public/app.html`. Local
paths resolve under `public/` without Internet. Classic scripts share a scope
and run in document order before `app.js`; no frontend ES module imports. Local
`fetch('/api/path', {method:'POST', headers:{'Content-Type':'application/json'},
body: JSON.stringify(value)})` and GET requests use a bounded queue. The host
selects the Capsule, revision and generation. Each call is independently authenticated
and checked by the server. Only text or JSON bodies cross the bridge; no cookies,
headers from Unum or direct capsule binding. External GETs use the restricted transport below. Close, frame
reload or bridge failure tears down the channel. While open, the viewer polls
for revocation every 15 seconds. Already displayed data cannot be reclaimed.

**Only run trusted frontends.** CSP restricts common resource and connection
paths, but does not guarantee isolation from all network egress, including frame
navigation. Scripts may transmit Capsule contents, including earlier private copies,
spoof interfaces or stall the tab. Execution consent covers this risk even when `fetch` is blocked.
There is no OS isolation or guaranteed per-frame CPU quota. Do not put secrets
in source, user input or stored data. The fallback form renderer never executes scripts.

### Capsule permissions

The owner reviews requests and binds aliases in the capsule UI. Editing
`capsule.json` requests access; it never grants it. All entries (tools,
view backend and refresh) share the capsule's grants. Requests combine
`permissions` with every tool's `calls` and the origins of its `fetch` URLs.
The owner editor shows Inherit, Allow, Ask and Block. Inherit removes the
stored override; it does not copy today's global decision. Newly declared
capabilities inherit immediately, so under Allow all a declaration can enable
network access without another prompt. Existing explicit decisions, including
legacy Ask entries, remain. An absent declaration never inherits authority.
Capsules do not borrow the agent's profile. Network defaults follow `fetch`
for HTTP(S) and `net` for TCP/TLS. Explicit blocks, mandatory ceilings, exact
bindings, service routing and operation-specific checks still apply. Views and
automatic refresh cannot answer interactive approval prompts.

For eligible reads and exact capsule origins, approval cards distinguish once,
this conversation, always and deny. Remembered agent reads belong to one agent,
not the global policy. A capsule origin approval includes writes to that origin,
not other origins or a Vault binding. Persistent capsule choices are saved after
a successful outer run, conditional on unchanged source, permissions and global
policy. Do not retry a completed operation to save an approval preference.

For example, alongside the manifest's top-level `tools`:

```json
{"permissions":{
  "tools":["notes_search"], "network":["tls://mail.example.com:465"],
  "credentials":{"mail":{"title":"Mail login","kind":"login","origins":["tls://mail.example.com:465"]}},
  "environments":["workstation"], "profiles":["work"]
}}
```

`ctx.permissions.tool(name)` and `.network(origin)` return `allow`, `ask` or `deny` (including undeclared). Only the operation can prompt; a lookup never does. Only `allow` makes `ctx.permissions.hasTool(name)` or
`ctx.permissions.hasNetwork(origin)` true. Check bindings with `ctx.permissions.hasCredential(alias)`
(or `env.permissions` in `server.js`). Each grant is independent.

**Agent policy** is separate. Agent calls inherit global decisions
unless the agent overrides them; delegation limits still apply. Within each
layer, a rule for one capsule ID takes precedence over **All capsules** for
that action, then ordinary tool rules and defaults apply. For example, block
Run for all capsules and allow it only for `weather` in the same layer.

* **Read** covers listing, source inspection and validation. Blocked IDs are
  omitted from listings.
* **Create** applies to `capsule_create` and `capsule_save` with `revision: 0`.
  It is a shared rule only, even when the caller supplies the new ID.
* **Edit** covers saves to existing revisions, file writes, edits and
  `capsule_delete_file`. Removing a file does not delete the capsule.
* **Delete** permanently removes the capsule, private data, history and
  ID-specific rules. `capsule_delete` requires `capsule` and the exact `revision`
  and `generation` from `capsule_list` with `library: true`. Both `capsule_save`
  and `capsule_delete` require an interactive, non-delegated owner turn.
* **Run** gates execution, including previews, captures and saved tools.
  Owner views also check Run; unattended refresh needs standing Allow.
  Run neither binds credentials nor replaces capability checks.

Installed tools and live `server.js` POST handlers can use `ctx.net` or `env.net`.
A `tls://host:port` grant covers TLS (default). Plain sockets require `tcp://host:port`;
STARTTLS needs both on the same port. `ctx.vault.get('mail')`
(or `env.vault.get('mail')`) returns opaque fields for verified TLS matching the
bound credential's origin. The server can relay those bytes. See the [socket API](crates/core/skills/capsule-development/references/backend.md#tcp-sockets).

### View access

A local-only view needs no manifest.

* **Network requests**: Approved HTTP(S) origins may use any reachable host and port.
  Fetch runs from the server network, including loopback and internal services.
  Operators must isolate the server and configure egress and service authentication
  accordingly; perimeter firewalls alone do not restrict same-host services.
  Vault credentials still require HTTPS and independent authorization. Redirects are manual by default.
  Plain `server.js` GETs accept any or missing Content-Type; use `.text()`,
  `.json()` or `{binary:true}` and `.bytes()`. Check status even for non-2xx responses.
  URLs can transmit previously saved data. Browser views support approved HTTP(S)
  GET in `app.js` and static classic scripts and stylesheet links in `app.html`:
  `<script src="https://cdn.jsdelivr.net/npm/dayjs@1.11.13/dayjs.min.js"></script>`.
  Use exact versions and direct URLs. Standalone UTF-8 JS/CSS, text and JSON
  load through the authenticated streaming host, not a direct browser
  connection. Dependencies execute in order before `app.js` in the isolated
  frame. No module graph, SRI, external images, fonts or CSS imports. When
  offline, dependency tags are skipped; handle missing globals. Remote code
  can change and call the same local endpoints as the Capsule UI.
* **Tools**: use `env.UNUM.search({query:'notes'})` for discovery and
  `env.UNUM.call('notes_search',{query:'travel'})` for an approved tool.
  Use POST for mutations. Revoking access cannot undo external effects.

A frontend gets only the responses implemented by its backend, not credentials, a tool
bridge or `env`. Never forward arbitrary tool names from the client. Return
only necessary fields. A trusted backend can still disclose data or send it
through connected services. Browser scripts may also initiate POSTs on load.

Never retry uncertain writes.
Preview has no live access. Views have the same time, call and size limits as chat
(see code mode above). A read that names no `generation` always gets the current
data; a POST must name the exact current one.

### Capsule-controlled UI

The host owns isolation, access prompts, and launch or security failures. The capsule owns loading, cached data, errors, offline behavior, refresh controls and recovery. There is no host refresh button or data-age banner. Existing `refresh` declarations still run on open, but are optional.

- `unum.call('lookup', {id:42})` invokes an explicitly exposed tool (`"view":true` on its own manifest definition). Only the mounted project and revision can be used. The reserved `/api/__unum/` namespace never proxies arbitrary host tools. Calls use the same authenticated POST, generation guard, worker limits, SQL/KV and applicable view permissions. Only the JSON result returns, never worker diagnostics. A missing exposure, invalid arguments or failed execution rejects with `.code`. Do not retry uncertain writes. File grants, nested capsules, browser tools and Vault credentials are not available through this API. Declared HTTP(S) GET requests remain origin/path scoped and require an approved network origin.
- `unum.on('refresh', callback)` subscribes and returns an unsubscribe function. Existing `unum:refresh` events remain supported. `unum.refresh()` can request a run; the response may still be running. A lost POST response triggers status reads only. Render errors and retries in the capsule, not in the host.
- When the declared browser refresh reports `login_required`, a trusted button can request `unum.browser.signIn()`. No account, profile or URL comes from the page. The host confirms the current profile and origins, revalidates the run and opens a private viewer. A remounted page receives an idle event with `signIn.ok`: the viewer closed, not necessarily a successful login. The capsule decides what happens next. No forced retry.

### Automatic refresh

A view can run one declared tool on open. Add this entry to `capsule.json`:
  `"refresh":{"tool":"collect","args":{},"minIntervalSeconds":60,"browser":{"profile":"work","origins":["https://www.example.com"]}}`.
  `browser` is required if the tool or a capsule it calls uses `browser_*`; origins
  are exact HTTPS origins. `profile` names an owner-bound alias
  in `permissions.profiles`.

Refresh runs unattended with the capsule's grants, without an agent or
conversation. Browser tools
work only while the page, the control's destination and any navigation stay within the declared origins and profile.
Vault logins, codes, uploads, downloads and handing over control are unavailable.
Any website dialog during refresh, even one that disappears immediately, ends it
as `needs_attention`. Browser refreshes stage capsule storage and SQL changes,
including those of nested tools, until all tabs have closed without a dialog.
This cannot undo requests already sent to websites. One
run at a time per capsule; nothing retries by itself. Editing or deleting the capsule, revoking access or
suspending the account stops it and closes its tabs. If a view writes meanwhile, the
view's data stays and the refresh fails.

`POST /api/capsules/{id}/refresh` with `{"revision":2,"force":false}` starts a run,
joins a running one or returns the recent result within `minIntervalSeconds`; `force`
skips the interval. `GET` and `DELETE` with `?revision=2` read the state and stop it.
409 means another revision, 403 refresh not permitted. A tool reports a lost sign-in by
throwing `Error('LOGIN_REQUIRED https://www.example.com/login')`. For that case
`/ws/direct-browser/{profile}?capsule={id}&revision={n}` opens the declared profile
only for that revision and closes when access or the capsule changes. A
following refresh waits (30 s at most) until closed tabs of the profile have saved
their site data. It does not wait for, or see unsaved changes of, tabs still in use.
It never replaces site data that another session saved while it was running.
Old feed files are retained as inert source only, with no grants or snapshots.

## Agent file access

Connected environments grant shell access as the OS user. Use `env_list` and
`env_exec`; filesystem commands need no separate agent tools. Project root
instructions are loaded automatically. Use explicit `cwd` for nested folders:
ancestor `AGENTS.md` files are included with the result, not inferred from shell text.

`file_list` and `file_search` browse the signed-in owner's global Files timeline.
Pass `conversation_id` (`current` or a UUID) to filter transfers by chat. A
published file survives its original chat; drafts, queue reservations, staged
outputs and removed files are excluded. `file_copy` materializes the original
in an environment. Use `file_send` to publish a processed snapshot, or to
re-share an existing ID by reference. Sending does not trigger model input.

`file_write` creates an unpublished UTF-8 draft. `file_edit` applies atomic literal,
line-range, insert and append edits to the original coordinates of one text ID.
Every success returns an independent new ID without changing or linking the source.
Draft IDs work in any chat of the same account and do not expire; send by ID to
publish. Drafts stay out of the Files timeline. `file_preview` returns raster images or a static offline
HTML/Markdown rendering (up to 2 MiB, configured browser required) to the model,
not the Files timeline. Document screenshots stay in memory for that agent run and are never stored. It supports viewport sizing, scrolling and expanding details.
With `javascript: true` it runs an HTML file that Unum wrote with `file_write` (or edits
of one), performs up to 12 click, fill, select and text checks, and returns the final
screen, console output and errors. Uploads, environment files and copies of them never run.
It runs without asking under **Allow** or a rule that allows the tool. Otherwise it asks,
and one consent can cover the chat until permissions change or the server restarts. Ask and
block rules always apply. Scheduled tasks cannot run scripts. The opaque
sandbox blocks network requests but is not an OS-level boundary. Static markup and
styles may differ from the client.

`file_read` accepts a published ID or a text draft. Select numbered
lines, tail or literal find with context, an oriented image
crop and detail, PDF pages (up to eight per read; text or rendered pages), or
an audio excerpt (up to 300 seconds, mono PCM WAV at up to 16 kHz). PDFium
runs in bounded WebAssembly without host downloads. Audio input targets
Gemini and audio-named Chat Completions models, not Responses or Messages.
No alternate model or transcription service is called. Model history keeps
media references and selection parameters, not base64. Direct user image
uploads and already-visible capsule captures retain their existing behavior.

### Reusing a chat attachment

Right-click a chat file (long-press on mobile) and choose **Attach to message**.
The same composer accepts both new uploads and files from earlier messages, in
selection order. Removing a reference from a draft does not discard the original.

`user_message` and `queue_add` keep `attachments` as the ordered list of IDs.
The optional `attachment_refs` array identifies the subset already shared in
that conversation. Other IDs retain single-use upload semantics. The server
resolves names, sizes and image inputs from the stored originals. Reusing a file
does not create another Files transfer, copy bytes or renew its retention.
The model receives the original Files IDs, so `file_read` can inspect them.

## File previews

Open a chat attachment, screenshot or shared file to view it without changing
it. Wide chats keep the conversation beside a resizable preview. Close the
preview before leaving a narrow chat. Saving or opening a copy in another app
does not write it back. Web clients download instead of launching a native app.
Linux desktop builds need `libmpv-dev` and `libepoxy-dev`. Install
`libwebkit2gtk-4.1-dev` (>= 2.38) before building to include the Capsule viewer.
Release builds require WebKitGTK. The AppImage uses host libraries: on Ubuntu
install `libmpv2 libepoxy0 libwebkit2gtk-4.1-0` (including the WebKit helper
processes and sandbox dependencies). Only builds compiled without WebKitGTK
can fall back when that shared library is missing.

The Flutter client resolves a file source to a bounded snapshot. The renderer
never receives a bearer URL. Only authenticated CoreApi requests fetch data;
core streams object-store reads including single byte ranges. Text previews
show complete files up to 5 MiB (32 MiB for HTML/HTM). Larger text files are export-only; known
oversized text attachments skip both body and thumbnail reads. Rich formatting
is limited to 512 KiB of input except for HTML/HTM (32 MiB, 131072 nodes and 256 levels). JSON falls back to plain text beyond 64 levels
of nesting or 1 Mi UTF-16 units of formatted output. Large or long-line text
uses virtualized blocks, including during search (first 10,000 hits). Archives
are limited to 8 MiB (16 MiB inflated gzip); other binary previews to 32 MiB.
Media playback uses a local snapshot, not a network playlist. HTML and HTM previews rebuild allowlisted static HTML, inline CSS and basic
SVG in an opaque sandbox with a restrictive CSP. Automatic previews disable scripts and remote resources.
Detail previews support same-document fragment links without JavaScript.
Run is available for every HTML document, without scanning for scripts, and
asks for consent for this snapshot only.
Inline scripts run inside a separate opaque sandbox with no API bridge. CSP
restricts connections, resource loads and navigation; this is not an OS-level
network or CPU boundary. Only run trusted files. Stop, source view, search or
closing the viewer discards the session. Each HTML attachment up to 2 MiB can preview inline,
including in groups. Without a supported surface, the viewer falls back to
inert text. Source view and downloads retain the unmodified original; external
apps do not apply these restrictions. Standalone SVG supports passive vector primitives only.
No document is sent to an external conversion service.

The detail viewer opens BLEND, FBX, GLB, self-contained glTF, OBJ, STL and
PLY snapshots (up to 32 MiB per file; compressed BLEND scenes may expand to 256 MiB) locally in the sandboxed file surface. It uses a
packaged Three.js renderer, not Blender, a conversion API or a CDN. Only the
bundled viewer code runs; external files, scripts and network resources are
not loaded. Drag directly on the model to orbit, pinch or scroll to zoom,
and use two fingers to pan. Use the gallery arrows to change files.
Double-click or use Reset view to fit the model. This is a static preview,
not a Blender render: modifiers, textures and materials can differ. Without a
compatible WebView and WebGL 2, a Blender poster is shown when available.
Automatic thumbnails never start the 3D renderer. Export uses the unchanged
original. See [viewer build notes](scripts/model-viewer/README.md).

New image uploads retain their original bytes, including metadata, when saved
or copied to a project. Model inputs and gallery thumbnails are separate
oriented, scaled and re-encoded derivatives.
Old uploads remain available as stored; discarded originals cannot be restored.

Branching a chat shares the files referenced up to the branch point. It does
not copy bytes, create transfers or extend retention. Sending the same file
again records a transfer in the sending chat. Files outlive their chats;
keeping, deleting or expiring a file applies to all chats that reference it.

Chat attachments and the date-grouped Files gallery share a preview pipeline.
Pinch the grid or use its size menu; long-press to select files. Bulk actions
apply once per underlying file even when it appears in several transfers.
The viewer navigates the originating message or filtered results. Its thumbnail
strip, original conversation and retention details, and document search are
available without closing it. Multi-page PDFs have a separate page strip.

Authenticated image and audio thumbnails are generated on demand and cached in the
configured object store under `unum/thumbnails/`. The original attachment
record governs access and cleanup. PNG derivatives are at most 320 pixels
on the long edge, without source metadata. Older servers and unsupported
images fall back to bounded client reads. MP3, FLAC and AAC (ADTS or M4A) waveforms use actual samples from a bounded
opening excerpt (up to 4 MiB input and 480,000 frames), not the whole track.
Other tiles use document excerpts,
first pages, or inert media metadata from the client; embedded posters and
PCM WAV waveforms do not require starting a player. Unavailable or oversized
previews retain a type icon. No thumbnail is required for export.

## Messages during a reply

Sending while Unum is working steers the current reply by default. Choose
steering, queueing or **Interrupt and send** in **Settings ? Chat** for a tap
or Enter. Long-press or right-click Send to choose for one message only.
Dismissing the menu keeps the draft. Ctrl/Cmd+Enter queues instead of steering
or interrupting, and steers instead of queueing. A paused queue stays paused.

Interrupt requests cancellation and starts the new message ahead of waiting
follow-ups, without a separate Stop command. It cannot undo completed changes
or guarantee cancellation of external work already in progress.

By default each follow-up starts its own turn, in order.
Steering takes effect at a model boundary, after the whole tool
batch (including any outstanding user response), not by cancelling a request
or undoing an action. If the run has already ended the message stays in the queue.

By default, all steering messages waiting at the same model boundary are delivered
in order in one model request. **Settings → Chat** lets you choose **All at once** or
**One at a time** independently for steering and follow-ups. These server-wide
batching choices apply at the next delivery, including to messages already queued.
The default send mode only affects new messages.
Batched messages keep separate transcript entries and attachments. Editing a
message holds it and later messages of the same queue until the edit is released.

The queue above the composer is shared across devices. Select the numbered
list button to see messages, pause delivery or resume it.
Tap a message to edit it in the composer area without replacing the current draft.
A confirmed edit holds that message until save, cancel or socket close. It never
clears a stop or failure pause. Drag a handle to reorder, use × to remove, or
long-press/right-click a message for actions including applying it to the current reply.
Delivery is automatic. After a stop, a failed turn or a server restart, select
**Send queued messages** to continue. Attachments stay reserved until delivery
or removal.
Queued text is literal. The composer handles `/goal` commands before queueing. The queue holds up to 100 messages
and 1 MiB of text per conversation. Test with `scripts/test queue`.

### Goals

Send `/goal <objective>` to keep working toward one verifiable outcome in
this conversation. When you explicitly ask Unum to keep working until an
outcome is reached, it can also call `goal_create` in the current turn.
This starts a fresh goal if there is no goal or the previous one is complete.
The agent cannot replace unfinished work on its own or change permissions. Only the main
agent can use goal tools. `goal_get` reads this conversation's goal (including
inactive states) or returns null. For an existing goal, `goal_control` can
pause, resume, switch or revise the goal based on your request in context.
Clearing it requires an explicit deletion request. Like `goal_update`, it runs
automatically unless a permission rule requires approval or denies it.
Each conversation has one saved goal. Separate tasks can leave it intact.
For the same permissions, the main agent keeps the same goal tools on user turns,
automatic report follow-ups and recovery. Reports are data, not authorization.
The server checks actions against the current state and permissions. A user-role
snapshot of the active objective or inactive status stays at a fixed history
boundary in the live conversation, outside the stored transcript. New input and
worker reports do not move it. If compaction consumes that boundary the snapshot
follows the summary. Changed goals replace rather than accumulate snapshots.
Editing replaces the objective of an unfinished goal in one step without
stopping the turn. A paused or blocked goal stays that way unless you also ask
to resume it. If the edit fails, the previous goal is kept.
Pausing or clearing an active goal stops
this turn and holds queued messages. Resume continues in the requesting turn.
Synchronous and background subagents cannot discover or invoke goal tools.
The target button above the composer, beside the queue,
opens the goal and its controls. `/goal` opens the same panel. Use
`/goal pause`, `/goal resume` or `/goal clear` to manage it. A completed goal stays
visible with a checkmark beside **Goal** until cleared or replaced. Send `/goal <objective>`
to replace it without clearing it first. For unfinished work, confirm the
replacement when prompted. If the goal changes before confirmation, review
the current goal and try again. Ordinary queued messages remain follow-ups;
steer to give input during the run. Pausing an active goal also holds pending
messages. Send or remove them before resuming. Resume resets the displayed continuation count.

The foreground model sees the original objective even after compaction.
A plain progress reply continues the run. `goal_update` reports verified
completion or a blocker; the model must then finish its answer without new
tools or intervening input. This is a model assessment, not independent
verification. No additional permissions are granted. Automatic reminders are
not user messages. Continuation and model step counts are informational only;
repeated plain answers do not pause a goal. Stopping, a failed turn or server
restart pauses active work. Check side effects before resuming.

### Background subagents

`subagent_run` waits for a batch. `subagent_spawn` uses the same tasks but
returns batch and run IDs immediately. The conversation owns the workers:
you can send a new request, switch chats or disconnect. The numbered agent
button above the composer opens active runs for inspection or cancellation.
Expand the original batch in the transcript to review completed runs.

Completed reports have a separate inbox. Unum picks them up at a model
boundary or starts a follow-up when idle. Steering and deliverable queued
messages take precedence. Pausing the message queue does not pause workers.
Stopping the foreground reply leaves detached workers running, but holds
automatic replies until the next successful turn. A server restart marks
unfinished runs interrupted instead of replaying their actions. Saved pending
reports can be picked up on the next user turn.

Task text and terminal reports have no delegation-specific length cap. The title
is display metadata (160 characters). Model, transport and context limits still
apply. Each run stores its original final report, separate from the inspector's
bounded activity previews. Synchronous results include run IDs too. Large reports
that would crowd out context are represented by their ID, `truncated: true`,
`chars`, `bytes` and retrieval instructions. This applies to synchronous batches,
automatic delivery and explicit waits. Reading does not consume a pending report.

The foreground agent has these controls in this conversation only:

* `subagent_read({id, offset?, limit?})` reads the saved final report, not tool
  calls or private history. Offsets count Unicode scalar values from zero;
  the default page contains up to 4096, maximum 32768. `next_offset` is null at EOF.
* `subagent_send({id, message})` queues input for a live background worker's
  next model step. A receipt confirms queuing, not execution. Pending input is
  local to the live run and does not interrupt tools or survive cancellation or
  restart. Background workers can use `subagent_notify({message})` to send an
  intermediate report to the parent. These reports carry `worker_id`, not a
  terminal `id`, and do not satisfy or get consumed by `subagent_wait`.
* `subagent_resume({id, task})` starts a **new** background run with the original
  profile under current permissions. No approvals or unfinished tool calls are
  replayed. Recent private model history is cached in process (up to 256 entries
  and 64 MiB total, scoped by account, conversation and run). On cache miss or
  restart only the saved task and public result are available. The resumed worker
  receives a notice about that fallback.

* `subagent_list({})` returns `runs` with ID, batch, title, status and step
  count for live runs and the 20 most recently started finished runs. It does
  not consume reports or expose worker prompts, transcripts or tool outputs.
* `subagent_wait({ids, mode, timeout_ms?})` waits for `any` or `all` selected
  runs to finish. The default is 30,000 ms; the range is 0–120,000 ms.
  It returns `runs`, `timed_out`, `interrupted` and any still-undelivered
  `reports` for those IDs. A report returned here is not announced again.
  Steering or stopping the reply ends the wait without cancelling workers.
* `subagent_cancel({ids})` requests cancellation and returns `cancel_requested`
  IDs. Every ID must identify a live background worker or none are signalled.
  A request does not undo actions or guarantee immediate termination.

Both ID lists accept 1–16 distinct run UUIDs. The controls inherit delegation
permissions and cannot be called by workers, scheduled agents or JavaScript.

## Conversation context

Each account has one permanent global chat named Unum. Opening `/` resumes it;
select Unum above Search in the sidebar to return to it. New chat (`/new`) still starts a
separate conversation. The main chat uses the same agent, settings and context
handling as ordinary chats, but cannot be archived, deleted or renamed.

The `LLM token usage` tracing event reports provider counters when available.
`cache_hit_ratio` is cache reads divided by total input, including cache writes;
`uncached_input_tokens` is total input minus reads. Missing metrics are omitted,
not treated as zero. These are request measurements, not billing estimates.

The composer meter estimates the next input, excluding unsent text and files.
Opening or reconnecting restores a conversation snapshot and follows live changes,
including committed tool results and compaction. Open the meter for details.
Type `/` for commands. `/compact [focus]` requests a handoff without starting a normal reply,
and `/help` lists commands. Escape a leading slash with `//`.

Core checks the active model before each generation, including after tools.
Switching models affects the next turn, not other idle chats. All percentages
below refer to the available history budget, not the full context window.

- Automatic compaction starts when history reaches 90% of that budget.
- Unum aims to keep recent exchanges verbatim up to the smaller of 25% of
  the budget and 64,000 tokens. Tool calls and their results stay together.
- There is no fixed post-compaction target. Unum accepts a valid handoff only
  if the handoff and retained history together use fewer tokens than before
  and fit within the history budget.

The active model normally summarizes older exchanges in one request. If the
input cannot fit in one request, Unum splits it into bounded batches and
combines the results into one handoff. These calls belong to the same attempt,
not separate retries. The original transcript stays intact. Expand the compact
marker to inspect the handoff. Summaries can lose details and incur model fees.
A partial summary never replaces a saved checkpoint.

If routine automatic compaction fails, Unum can try once more at the same
checkpoint with the same model configuration. Generation can continue while
the input still fits. This limit does not apply to manual `/compact` requests
or to compaction required to fit the input. Each generation gets at most one
overflow recovery. Unum rejects a request that still cannot fit rather than
silently truncating it.

The context window is automatic, using provider metadata and built-in model
limits. A chat saved with an override keeps it. Unknown models default to
32,768 tokens. Counts are estimates, particularly for models without a
matching tokenizer.

Run `scripts/test.sh ui-context` for the mock switch and command flow, or
`cargo test -p unum-core million_to_ -- --ignored` for large switch fixtures.
After `cargo build -p unum-core`, `uv run scripts/eval_compact.py --scenario coding
--manual 10` runs a local mock evaluation (`chat` and `tools` are also available).
Adding `--live` is **billable**: uses `opencode-go/deepseek-v4.1-flash` with
`BIFROST_BASE_URL` and `BIFROST_DEV_API_KEY` or the LLM settings in `deploy/.env`.
The disposable server receives synthetic records only. The report separates
protocol checks from exact-string recall and obsolete-value mentions.

Page reads: `await page.text(css)` (trimmed text or null), `page.exists(css)` (boolean), `page.attribute(css,name)` (string or null), `page.links(css)` (matching links and links inside matching containers, in order, as `{text,href,ref}`; duplicate URLs may represent distinct elements). Await each method. Each read takes a fresh snapshot. Actions accept a numeric ref, unique CSS selector (requires browser_snapshot), or Element from this page’s latest document or waitFor. Re-read after actions. For selects pass the visible label directly, not an option value. A host denial terminates the run, including cleanup; do not rely on JS catch/finally after refusal or retry.

## Browser scopes

Use `await page.scopes()` for scope metadata (`type`, `id`, `hostRef`, `parent` index, `readable`). Scope reads use browser_snapshot. `const f=await page.frame('iframe#app'); const s=await f.shadow('x-list'); return await s.text('h2');` Each host selector must match exactly once. `text`, `exists`, `attribute`, `links` and `waitFor` accept final options `{deep:true}` for readable descendants, e.g. `await page.links({deep:true})`. Use `await page.waitFor('button.next',{deep:true,timeoutMs:3000})` for delayed descendants. Selectors never cross a boundary in one CSS expression. `document()` stays local. Scopes have click, type and select with the usual tool permissions for same-origin UI only. Rebind after frame navigation. Press, credentials, tab lifecycle and transfers are not scope operations. Child documents not in the same Chromium snapshot, opaque origins, closed roots and unapproved origins are not traversed. Other accepted origins are read-only. Web content is untrusted. No auto navigation or retries on denial.

## Tool availability contract

Classify each built-in in `crates/core/src/host_features.rs`. The inventory test compares
against `agent::builtins()`; dynamic services still require their own scoped registry.
Host requirements are not permission grants. Use the same classification for discovery,
validation and dispatch; check policy, declared calls and live resource bindings separately.
User input tools are foreground-only, not callable from capsules. Snapshot text, DOM and
detached documents use the same `browser_snapshot` permission and bound profile.
Refresh also needs a declared browser origin and no interactive approval. A view has no
agent turn: its supported handlers and isolated backend-only calls must be reflected in
both search and execution. Workers may publish using `file_send` via the live parent,
not by implicitly exporting runtime outputs. Add a positive and a negative test when
changing a host requirement, including revocation for grants with external effects.

## Tests

Run `scripts/test accounts` for mock OIDC, the pre-account PostgreSQL upgrade,
opaque session and envd tokens, live cross-owner isolation and idle resource
regressions. `scripts/test --profile external` checks the three PostgreSQL pool budgets
and schema lists before/after adding users and after restoration with Moto S3.

The local runner works from a native Windows, macOS or Linux worktree.
Use Python 3.11+ (`python3` where appropriate), Git and the native SDKs for
selected targets (Rust/Cargo, Flutter/Dart, uv and Playwright Chromium).
Use the same commands from PowerShell or a POSIX shell:

```text
python scripts/verify.py test --plan
python scripts/verify.py check
python scripts/verify.py test --quick rust:unum-proto flutter:loading
python scripts/verify.py test
python scripts/ui_check.py --strict
uv run scripts/ui/capture.py chat.new
python scripts/stats
```

Below, `scripts/test` and `scripts/check` are Bash shorthands for the Python
entry points. Windows runs Python and SDK launchers directly, never WSL.
Bash syntax checks are deferred on Windows and when Bash is unavailable.
Named integrations use native processes unless a container profile is selected. See
[Integration isolation](#integration-isolation) for suite-specific constraints.
A plan is not a claim that an unavailable suite passed.

By default, automatic selection in `scripts/check` and `scripts/test` lists
Docker CLI and Compose checks and all integration suites (including
native suites) as `Deferred` rather than running them. This includes Compose
rendering tests for `scripts/` changes. Add `--with-docker` to restore the
supported automatic integrations. Foreign desktops are reported separately;
an explicit unsupported target still rejects the entire request.

```bash
scripts/test --plan                  # merge base with main + local files
scripts/check                        # scoped static checks
scripts/test                         # scoped tests and visual evidence
scripts/test --base origin/main      # choose a different comparison ref
scripts/test --quick flutter:loading # repeat the same tests, not cached results
scripts/test --quick flutter:loading --plain-name 'note search' # narrower feedback
scripts/test --with-docker --plan     # preview deferred checks before opting in
scripts/test flutter:chat            # named group or flutter:<test basename without _test>
python3 -B tools/pg-capsule-fixture/workspace.py --root /usr -- cargo test --locked -p unum-core
scripts/capture chat.new settings.mcp # mock-only; see scripts/ui/README.md
scripts/test ui-mcp 'ui-requests*2'  # native server, mock envd for approval contracts
scripts/test --quick flutter:chat_reconnect --tag chat_goal
scripts/test --plan --observe-impact  # optional analyzer estimate; never drops tests
scripts/test-migrations              # conversation, provider and Vault upgrades on disposable Postgres (Docker)
scripts/test --profile external      # disposable Postgres restore and Moto S3
scripts/test --full --with-docker    # legacy scripts/test.sh, including native suites
scripts/stats [--all]                # timings, failure counts, capture cache (all worktrees)
UNUM_TOKEN=<session> scripts/smoke.sh # optional read-only connection check
```

On WSL the wrappers put a Linux Flutter SDK and cargo first on PATH, so the Windows
SDK under /mnt/c is never used (UNUM_FLUTTER_ROOT picks another SDK), and
generate localizations in a fresh worktree. scripts/ui-check runs the strict
tinyrack_ui check from a native executable cached per design revision in
~/.cache/unum/ui-check.

### Choosing a regression scope

| Command after `python scripts/verify.py` | What it proves |
| --- | --- |
| `test --plan --why` | Preview the local scope, triggering paths, contract/import reasons, deferred suites and their resources. Does not execute checks. |
| `test --iterate` | Feedback during edits. Keeps direct and mandatory contract checks, lists final-only work. No Docker. |
| `test` | Final scoped local regression: adds relevant broad importer checks, screen audits, captures and surfaces. Not an all-platform result. |
| `test --with-docker --plan` | Inspect additional integration and native requirements. Prefer named suites for the risk at hand. |
| `test --full --with-docker` | Explicit full regression on this host. Other desktops and external recovery require separate runs. |

An explicitly named target replaces discovery. Always review final scope after
filtered runs. `scripts/verify_policy.py` owns reviewed domains, page tests,
legacy groups and renderer inputs. Per-file reasons combine by union. Direct
imports include `part` owners and re-exports. Shared library fallbacks also
follow transitive imports; scoped pages use feature rules and direct users.
Import scanning is a heuristic, not a Dart analyzer. Pubspec, deleted Dart
sources and unclassified app inputs fall back to all widget tests. Static
layout/control contracts stay selected for Dart library changes. Reviewed
nonvisual paths do not require an unrelated settings or chat screenshot.
Unknown top-level inputs remain fail-closed. CI still runs all Flutter tests.

`flutter:demo_core` runs focused demo behavior. `flutter:demo_scenarios` runs
all registered scenes at normal and stress sizes. `flutter:demo`, `flutter:chat`
and `flutter:settings` retain both. Final chat/page and shared UI changes
include the broad audit. Explicitly changed tests run even during iteration.
`renderer` runs the packaged capture shell in offline Chromium with a synthetic
channel, without a web build. Renderer changes require the Dart security tests,
this browser gate and relevant real WebViews; the gate cannot replace native
or full-stack consent testing. CI enforces it alongside the surface gate.

Workflow edits only run actionlint (or a YAML parse). Selection includes staged,
unstaged and non-ignored untracked files. If main is unavailable the default
base is HEAD. If an unknown change triggers the full fallback, the default
local plan defers it. For this fallback or a Docker-only change, `--plan`
remains a preview but execution exits 2 rather than passing without coverage.
Name the targets to run or request `--with-docker` explicitly.

Review the plan for risks it misses. While iterating, run only the smallest
relevant checks. Run required checks explicitly (including `scripts/test --profile external`
for persistence changes) or report them as unverified. CI does not cover every
suite. Docs alone require no build.

### Repeating and measuring local checks

Use `--quick` only with named `flutter:` or `rust:` targets. A successful
Flutter test with stable dependency, SDK and localization inputs lets a
repeat skip pub resolution; the tests still run. A changed or missing proof
falls back to a normal invocation. Use a normal run after changing external
packages or repairing SDK state. `--plain-name` filters Flutter tests only;
never report a filtered result as the full target. Web captures and surface
checks share one locked profile build, not browser results. Use
`scripts/capture --surfaces-only --rebuild` to force a fresh build.

The runner can overlap independent Cargo and Flutter work. Use `--serial`
for diagnosis. There is no global slot limit or CPU cap. In each worktree,
commands sharing mutable build outputs serialize via OS file locks in
`out/worktree-locks` (Windows byte locks or POSIX flock). The capture driver
also protects its own build under `app/build/capture.lock`. Commands needing
both resources acquire Rust first. The runner reports waits every 30 seconds
and times out after 30 minutes per resource. Direct SDK commands do not
participate in these locks. Keep build directories private to each worktree. Use one worktree
per edit stream; don't edit a tree during its final verification.

`scripts/stats` includes wall time, first completed check (including failed
setup), cumulative command and lease-wait seconds from `out/runs/*/summary.json`.
Concurrent totals may exceed wall time. The summary starts after planning;
measure the wrapper externally for end-to-end comparisons. Successful run
percentiles use nearest rank. Compare like targets and separate cold, warm
and contended runs; a mode-wide percentile is not a performance guarantee.

For an opt-in local latency check, prime the target once, then use e.g.
`python3 scripts/verify_bench.py quick --repeat 10 --max-p90 30`.
`mixed` and `quick` run the same protocol and loading tests, `focused`
filters to a single Flutter description, `web` reruns all surface checks,
and `capture` adds a scene. Compare identical targets in alternating order
on the same host; keep cold samples separate. Each sample runs real checks,
including wrapper startup. The first failure stops the benchmark. CI checks
the runner contracts instead of applying local time budgets on shared hosts.

### Integration isolation

The ordinary change-aware test runner defers named suites. Changes to the mock peer or its UI adapter also select a mandatory native `mock-contract` (including in the release profile).
Name targets or select a profile. `--plan` is side-effect free except that
`--observe-impact` explicitly runs a local, syntax-only Dart analysis. That
estimate counts matching identifiers and unknown inputs, not proven coverage.
It needs the existing app package configuration. It cannot remove checks,
even when Git, the analyzer, or an SDK is unavailable. For small changes use
`--quick` with `--plain-name` or `--tag` to run a subset; e.g. `chat_goal`
limits `flutter:chat_reconnect` to two goal lifecycle cases.

| Command after `python scripts/verify.py test` | Verification boundary |
| --- | --- |
| `--profile native` | Local `queue`, `vault`, `mcp-refresh`, `mock-envd`; no Docker CLI or daemon. |
| `queue vault` or `--profile native ui-files` | Explicit native selection. Repeat with `"queue*2"`. No automatic fallback. |
| `mock-envd` | Real loopback server and env-hub protocol, in-memory fixture only. |
| `--profile container` | Local Compose config, queue, private Chromium/CDP checks. With names, runs just those container suites. |
| `--profile external` | Disposable PostgreSQL databases + Moto S3, crash/restart and restore. Not SQLite emulation. |
| `--profile release` | Local regression only: host full including native clients, Compose, scripts, accounts, surfaces and external. No signing, publishing, push or deploy. Not a replacement for release CI. |

`--with-docker` is the legacy explicit opt-in, including for `--full` execution.
`scripts/test.sh` is the legacy **container** wrapper, not the local default.
`--full --plan` alone just previews. Never silently downgrade `browser`,
`ui-browser`, `e2e` or `external` to a mock; name their container or external
profile. Run shell-capable suites only in a dedicated test environment.

**Native lifecycle.** Build the worktree's debug server and, if needed, the
profile web app (`lib/main.dart`, separate from release and capture outputs).
Snapshots are copied before releasing build locks. Use a private target inside
the worktree; external Cargo target directories are rejected for server runs.
Each server leaf needs a **pre-provisioned, dedicated PostgreSQL 18 fixture**
under an absolute `NATIVE_PG_ROOT/<suite-id>/` with its own `port`, three
service databases and capsule broker. Use a peer socket or the loopback TLS
layout in `scripts/native_stack.py`. Never use deployment credentials or
reuse a partially migrated database. The fixture owner retains and retires
these databases. Static leaves do not need PostgreSQL. Other scratch files
and loopback ports are temporary; evidence and timings are recorded under
`out/runs/native-<id>/`.

For workspace database tests and the separate native Vault module on Linux,
set `UNUM_TEST_PG_ROOT` to a PostgreSQL 18 `usr` tree with `pg_trgm`. The
runner launches a private peer-only test cluster; this path is not a data
directory. Container Vault and browser modules instead run their own test-only
PostgreSQL fixture, without a host database mount. Vault uses loopback only;
the browser module also connects to its private CDP network.

`ui-models` and `ui-motion`
serve only a static app: browser routes simulate the API. Playwright tests
launch their own disposable browser contexts, never an installed profile.
`JOBS` optionally limits leaf fan-out within an invocation. Local processes
share an OS user: loopback and scratch directories are **not** OS sandboxes.

Native `ui-context`, `ui-projects`, `ui-requests`, `ui-subagents` and `ui-tour`
use the mock peer: exact fixture operations, no shell, host file access or
MCP execution. For real Linux envd semantics select the same names with
`--profile container`. `e2e` additionally checks a **real host** envd and
therefore requires a disposable test host, not just a container. The desktop
suites also exercise real bundled binaries and OS features. Do not use real
devices, personal accounts, live providers or production data.

**Container-only prerequisites.** Use a local Docker Engine with Linux containers, Compose v2, BuildKit,
`host.docker.internal` connectivity to the mock fixtures, and uv. Web clients
need Playwright Chromium. Preview does not contact Docker or install anything.
Unlike native loopback fixtures, container-facing mocks including Moto bind
all host interfaces on dynamic ports. Run those profiles only on an isolated
host/network; dynamic ports do not prevent LAN access. Only local socket
or named-pipe Docker transports are accepted; use a local default builder.

```text
python scripts/verify.py test --plan queue "ui-mcp*2"
python scripts/verify.py test queue "ui-mcp*2"
python scripts/verify.py test --with-docker --plan
```

| Host | Explicit suites and constraints |
| --- | --- |
| Windows, macOS and Linux | `queue`, `mcp-refresh`, `vault` (Cargo), `ui-mcp`, `ui-browser`, `ui-instructions`, `ui-turns`, `ui-history`, `ui-drop`, `ui-files`, `ui-models`, `ui-flows`, `ui-flows-phone`, `ui-motion`, `ui-tour-settings`, `ui-tour-settings-extra` |
| Windows, macOS and Linux | In container mode `e2e`, `ui-context`, `ui-projects`, `ui-requests`, `ui-subagents`, `ui-tour` use a disposable Linux envd image. `e2e` additionally requires Cargo for its native computer checks. |
| Windows, macOS and Linux | `external` runs PostgreSQL recovery and Moto S3 via uv. `browser` runs the Rust stdio fixture on the suite's private CDP network. `android` uses the host Android SDK. |
| Windows | `desktop-windows` builds and tests a native Windows bundle. WSL is not a prerequisite. |
| Linux | `desktop-linux` needs Flutter Linux x64/arm64, Xvfb and D-Bus. |

An unsupported explicit suite stops the entire request **before** any build.
`--plan` reports the restriction without running it. `--full --with-docker` runs the common
regression (including Android), plus the current host's desktop suite where
available. It reports foreign desktops as unavailable, not successful. There
is no macOS desktop scenario here. Run `external` separately as before.
The legacy `scripts/test.sh` wrapper still means full with no arguments.

Use `python scripts/verify.py test desktop-windows` directly on Windows;
run `desktop-linux` from Linux. A Windows run does not inspect guest
registrations or start a guest by default. Only to exercise the optional WSL
checks, explicitly set `UNUM_TEST_WSL_GUEST=unum_test` for that invocation
with an already running disposable distribution named `unum_test`. Do not
use a personal distribution. Run other native suites on their own hosts;
no source push, remote device or automatic host switching is required.

The `android` runner uses Android SDK platform-tools and the `unum_test`
AVD (arm64 or x86_64). Evidence goes under the suite's `OUT`.

`browser` builds `deploy/compose.module-test.yaml` only for that suite. The
Python driver talks over stdin/stdout to an unprivileged, disposable Rust
client on the per-suite CDP network. No CDP port is published or bridge IP
queried. The separate `vault` test still uses a native Rust client.

For visual PRs the Flutter job builds an independent baseline and one merge
profile. Surface and visual checks consume that same verified merge output;
the required visual job fails if its producer failed. Nonvisual changes still
run the surface invariant. Release web builds remain independent.

`scripts/integration_resources.py` is the per-suite dependency registry. Add
new suites there and in `integration_suites.py`; exercise positive and negative
selection in `test_verify_resources.py`. Only `browser`, `ui-browser` and
`e2e` use server Chromium/CDP. Host Playwright, Linux desktop Xvfb and the
server browser are independent. MCP, mock LLM and site fixtures start only
for declared consumers. `vault` checks the real server's 401 responses and
uses two ephemeral loopback origins for proxy and redirect behavior; it no
longer sends synthetic headers to a third party.

Fixtures that must be reachable from Linux containers still bind to host
interfaces on ephemeral ports. Use an isolated development host/network;
these test services are not authenticated production endpoints. Vault proxy
echo fixtures are loopback-only. Never point the runner at a remote engine.

In container mode the envd fixture is built once per run via `deploy/compose.envd-test.yaml`, not
part of production images or normal Compose startup. No host executable or
Docker socket is mounted. The Docker engine chooses the Linux runtime
architecture. Only the pinned Flutter **web compiler** runs as linux/amd64;
ARM hosts need amd64 emulation for that stage. API-only runs skip it.

Container suites share only the run's unique image tags. Compose projects,
volumes, leased subnets, fixture processes and OS-assigned loopback ports
are per suite. They use scripted fixtures, not deploy/.env or a real LLM.
The default is concurrent execution; set `JOBS=2` to limit suite fan-out for
one invocation. `KEEP=1` retains ordinary stacks, not fixtures; `external`
always tears down its own services. Logs and timings stay in `out/runs/<id>/`.
After unsetting KEEP, `python scripts/integration_clean.py --run <id>` removes
only inactive resources recorded for this checkout, not logs. `--stale` selects
inactive runs older than a day. Cleanup refuses interrupted runs marked
`incomplete`: inspect any surviving test processes before manual cleanup.
Without UI suites, images omit the web client.

For a separate, **billable** discovery behavior evaluation, set the Bifrost
LLM settings in the ignored `deploy/.env` (model `opencode-go/deepseek-v4.1-flash`),
then run `cargo build -p unum-core` and `uv run scripts/eval_catalog.py --live --repeat 2`.
This runs a disposable loopback server, synthetic skills, project, notes and
capsule, and a local MCP fixture. It checks actual provider calls and results,
not only final answers. Add `--distractors 1000` to test a crowded service.
No live environment or browser is paired.

### gVisor

Configure the browser runtime on the browser service itself.

```json
{ "runtimes": { "runsc": { "path": "/usr/local/bin/runsc" } } }
```
