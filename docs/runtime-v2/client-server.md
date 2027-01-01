# Client-only desktop and server consolidation

## Current baseline: 1284b9c (uncommitted worktree)

The latest rebase was `0b246df` → `1284b9c`. The prior baseline notes below are historical checkpoints, not the current migration numbering. The desktop is a URL client with envd and consented device capabilities, not a server. Deploy Core, PostgreSQL and Chrome separately with Compose or Kubernetes. Server data and capsule SQL require PostgreSQL; attachments may use a local volume/PVC or S3.

Keep Core `0065_connect_origin` and Vault `0007_connect_keys` unchanged. The unpublished Core migrations are `0066_runtime_resources` and `0067_capsule_stores`. Historical `db_image` and `capsule_imports` remain in the applied SQL lineage. The runtime does not import them. Before any production cutover, separately authorize the affected capsule IDs, stop writes and verify ownership, foreign keys and non-capsule data retention. Do not rewrite old checksums or drop legacy data on normal startup. Retired stores are fenced and the offline retirement path quarantines them; this is not an automatic purge. The replacement binding must match owner, capsule, epoch and active pointer before generation CAS.

### Integration findings

- MCP token creation and replacement now register the exact normalized endpoint. Mutable origin hints cannot retarget a dedicated credential. Project text is read once per turn. Model requests still recompute permissions and tool visibility; newly created skills are not injected into the current prompt. Both the fixed-prefix and immediate-revocation tests are required.
- Concurrent suites were changing a shared owner's permission revision while another suite awaited consent. Serialize these sections, retaining deliberate revocation tests. Poll the scheduled revision with a deadline; never resubmit the run. The denied file write must fail schema validation before approval or attachment. Synthetic server run `a9dc5a421dcb9fcc`: 737 checks, no failures in 202 s.
- Compact provider creation now participates in overlay history. Back → Cancel keeps the draft; Back → Discard returns to provider selection, then Back returns to the category. A collapsed tool disclosure consumes mouse drags before the transcript can select a preceding message. The widget regression selected ten characters before the fix. On Chromium the before/after selection-region PNGs match after the fix (`00de75ce1e464ec3`).
- A phone viewport alone does not enable touch. Test actual input modality, await Flutter text-controller synchronization and exercise private browser handback before and after clearing edited fields. Responsive gates cover desktop, tablet and mobile in both color schemes. The renderer and query-boundary gates passed. Flutter analyze clean; 1,931 passed, 4 skipped. Python discovery: 239 passed, 25 skipped.
- Container modules use a private PostgreSQL test fixture, never the production image. Vault test HTTP receivers bind inside the module's loopback namespace; the no-network container cannot reach a host loopback fixture. Only the observed path and exact-match bit return to the harness. Browser modules use the private CDP network instead.
- `stack-1284b9c001` passed kind PVC and Moto S3 persistence tests, including all three TLS database connections and the 32 KiB attachment. This predates the final HTTP shutdown change. Compose `stack-1284b9c003` persisted both backends but Docker reported Core exit 137, not OOM. PID 1 now handles TERM/INT and drains Axum before central shutdown. Require actual container exit codes, not only successful `compose stop`.

### Acceptance evidence after the shutdown fix

| Scope | Local result |
| --- | --- |
| Core end-to-end | `3affd04aaf9888a7`: 737/737, 143 s; MCP refresh passed; Core exited 0. |
| Queue | The idle-worker step timed out on that run. A one-second simulated worker delay did not guarantee a foreground turn boundary. `6d951096d30ba8f6` passed with an explicit loopback barrier after foreground `turn_done`, verifying worker completion only on the subsequent turn. No retry of a submitted command. |
| Modules | `984a283dd20df716`: browser 70/70, Vault 10/10, including exact header injection, no redirect and no cross-origin send. |
| PostgreSQL | 892 workspace tests passed, 54 ignored; seven selected fixture scenarios passed in nine executions including two restart phases. Clippy with warnings denied and workspace formatting passed. No active SQLite driver in normal/dev/build dependency tree. |
| Identity and search | Account and mock OIDC scripts passed. Connect restore simulation: 30 passed using isolated PostgreSQL with Docker mocked. Websearch: 18 synthetic HTTPS requests, 28 page targets closed. |
| Compose | `stack-1284b9c005`: `unum-radar-6a7401a8c1da` (volume) and `unum-radar-ed3b19522ed0` (Moto S3). Session, saved items, tags and attachment bytes survived restart. Core and PostgreSQL exited 0 before restart, all containers exited 0 at the end. A separate volume setup hit automatic address-pool exhaustion before creating containers. Radar now leases test subnets without pruning retained resources. |
| Kubernetes | `stack-1284b9c006`: `lab-pvc-final1284` and `lab-s3-final1284` passed TLS, SQL, session, 32 KiB attachment and saved-tag checks across restart. Both scaled to zero; dedicated node stopped. |
| UI | `stack-1284b9c006`: all 18 distinct web suites passed (`54d2cddb7fd4b74a` × 15, `7cf515745f7a4784` × 2, `756e69c09100c097` × 1), all Core exits 0. Motion ran separately with the three-changing-frame minimum intact. MCP waits for the initial focused input to synchronize before typing and verifies the complete token. Strict UI check passed on 250 files. |
| Client | Windows x64 Release verified envd after both navigation and drag fixes. Later text-only changes clarify that private inputs include non-password fields in English, Korean and Japanese. Browser viewer 35 passed. Chromium `7cf515745f7a4784` verified refusal, clearing, masked Hangul and subagent permissions. Mobile screenshots are emulated, not device evidence. |

These checks use isolated synthetic inputs and mock services. They do not prove enforcement by a NetworkPolicy-capable CNI, force-kill recovery, actual cloud storage, hosted CI, signed installers or device behavior. No production cutover, commit or publication.

### Follow-up: policy enforcement and crash recovery

The following isolated tests supersede the earlier NetworkPolicy and force-kill limitations. They are not live production tests.

**Browser network boundary.** A read-only home cluster check identified Cilium 1.20.5 with Kubernetes NetworkPolicy enabled and policy mode `default`. A separate single-node kind 1.34.0 cluster used the same Cilium version, Kubernetes IPAM, kube-proxy and a dedicated Docker network. The test used the `browser-isolation` policy from `deploy/kubernetes/base/browser.yaml` unchanged, a real Chromium pod with the reviewed Localhost seccomp profile, and ordinary clients labeled like Core or unrelated workloads. Chromium ran with no effective capabilities, NoNewPrivs and seccomp filtering. No CDP port was published.

1. Before policy creation, all three clients could read the CDP version endpoint via both Pod IP and Service. The browser pod reached a synthetic private listener on all three test ports.
2. With policy enforced, only the same-namespace `app=core` client could read CDP over TCP 9222. An unrelated client and a different namespace with the same `app=core` label both failed via both addresses. Browser egress to private listeners on TCP 80, 443 and 5432 was denied. The Core client still reached all listeners. DNS resolution via kube-dns succeeded with UDP and forced TCP.
3. A separate internal Docker network hosted a synthetic off-cluster TEST-NET destination, not an Internet host. With IPv4 masquerading disabled even the control client lacked a return path; those timeouts are not policy evidence. With masquerading enabled in the disposable cluster, the control reached 80, 443 and 8080, while the browser reached only 80 and 443. Cilium `Policy denied` events matched the exact denied destinations and all five ports, including retransmissions. Local evidence: `target/unum-np-a8853661/{base,results,final-drops}.log`. The test node and sink were stopped.

This verifies label-based IPv4 policy, not workload authentication. Restrict who may create or relabel pods in the namespace. Node/host-network traffic, other additive policies, IPv6 and actual production routes require separate review. No home cluster resources were modified.

**Database and attachment failure boundaries.** `python scripts/verify.py test --profile external` is destructive only to its newly reserved synthetic fixture. The harness pins the verified container ID before sending SIGKILL, rejects replacements and skips cleanup on detected ownership conflicts. `scripts/wal_probe.py` is part of that profile. Never supply deployment databases, buckets or credentials.

- `out/runs/e87190ecbeb2f386/external.log`: Core exit 137 with an interrupted turn and pending state. Logical dumps of Core, Hub and Vault were restored under their original names in the same PostgreSQL cluster, retaining broker role identities. Verified restored capsule state, account separation, Connect envelope and device unlink, pending report handling and attachment bytes from the retained Moto S3 bucket.
- The upload probe performed a checkpoint and a committed write. After the next object PUT it held the metadata INSERT in a transaction, verified the pending object and blocked writer, then killed PostgreSQL (137). Recovery logs showed WAL redo start and completion. With the same Core, the uncommitted row was absent, the object set matched the baseline, and both old and new files were readable. The original HTTP 400 on storage failure was a server bug. Only validation failures now return 400 (empty input and damaged PNG tested); the induced DB failure returns a fixed HTTP 500 without diagnostics.
- `python tools/runtime-v2-capsules/radar-preview/crash_atomicity.py stack-<local-tag>` is a separate Docker Desktop test. `unum-crash-17c88eef6d5d` observed a writer with an XID, both RowExclusiveLocks and a blocked `unum_api.finish` before killing Core. The HTTP request disconnected; the writer vanished. SQL, KV and generation stayed at baseline/2 before and after restarting Core, then advanced together to recovered/3. The PostgreSQL postmaster stayed up. Local log: `target/stack-wal-24c48e7e1642/atomicity.log`.

Post-fix regression (`1284b9c` plus uncommitted changes): 893 workspace tests passed, 54 ignored; Clippy with warnings denied passed. Isolated PostgreSQL external harness 32/32; Windows Python discovery 241 passed and 25 skipped. `0c95f58da138c53f`: server E2E 737/737 in 158 s and `ui-files` passed, both Core exits 0. Test output is retained locally; do not publish raw fixture logs or credentials.

These are targeted crash points. They do not simulate loss of a whole PG cluster, restore of S3 from independent backup, ambiguous COMMIT acknowledgement, power loss or interruption mid-byte-stream. A full disaster recovery exercise also needs role metadata, deployment keys and a consistent object backup.

## P0 baseline (historical)

`research/runtime-v2-phase0`: one rebase from `c583050` to `d4c5822` (0.1.48). No branch-only commits. Before rebase: 91 tracked edits and 127 untracked files. Verified all 218 against a private local snapshot; 201 paths not touched upstream matched byte-for-byte after rebase. Kept the automatic stash. Resolve 8 conflicts by retaining Connect, notification and navigation changes together with permission and resource settings. Keep all upstream migration hashes including Connect 0054–0064; the unshipped resource migration moves to 0065. Baseline Windows `cargo check --locked -p unum-core --bin unum-server` passed before P1. Earlier 0.1.47 results are not acceptance evidence.

## Work boundaries

- P1: clients connect by URL. Keep envd and device consent, Connect delivery, notifications, native WebView, server-side CDP. Retire desktop hosting, server binaries in clients, PG/CEF bundles, installers, smoke tools and old local settings. No removal of user data directories.
- P2: PostgreSQL only for Core, Hub, Vault, and capsule SQL. Preserve production non-capsule records; validate 0065 → 0066 → 0067. Test fixtures precede driver removal. Keep identity, roles and deployment keys separate. No capsule SQLite conversion.
- P3: Compose and Kubernetes are peers; test both with local volumes/PVC and S3. Browser and database are separate services.
- P4: exercise the common runtime, policies, approval, streaming, Radar and websearch on the new stack. Use synthetic data and mock models.
- P5: audit manifests, dependencies, compiled artifacts, ports, obsolete schema, workflows, fixtures, translations and documentation. Retain applied migration history. No deployment or production reset in this worktree.


## P1 verification checkpoint

The desktop Flutter launcher and packaging now omit the server, web service assets, PostgreSQL and CEF. Standalone envd remains consent-based. Server browser sessions use CDP, not a local CEF transport. Connect QR receipt remains mobile-only as before. The desktop retains invitation/approval features. Old desktop fixtures were moved outside the source tree into the ignored local archive, not deployed or deleted.

Windows on d4c5822: Core/browser-hub/CDP 714 passed, 51 ignored before the new migration test; Flutter analyze clean, 486 focused passes/3 skips after adjusting settings scrolling; scripts 200 passed/7 skipped. These are not full release acceptance tests. Windows widget views at 1280x800 and 390x800, light and dark, were attached for review. No native signed client tested yet.

WSL fresh build `p1-d4c5822`: real PG18.7 tests `postgres_connect_to_resources` (0064→0065 plus reopen, checksums and notification consent retained), `native_tls_scram` and `native_radar_roundtrip` including restart all passed. Fixtures stopped. Server persistence still has SQLite paths pending P2. Upstream advanced after the requested single rebase; no second integration attempted.

## P2/P3 interim checkpoint

Server entry validates three distinct PostgreSQL databases and logins before opening pools, except Core-only maintenance. Registry installation is migration 0066; the DBA broker remains separate. The test-only legacy conversion path is archived outside the source tree. WSL verified the 0064 upgrade, private TLS/SCRAM, account and store isolation and Radar restart with 0066. Compose configuration checks are not service execution. Remaining work includes removing SQLite from libraries and worker, external PG transport, actual Compose/Kubernetes runs and release verification.

The P1 narrow Windows capture is not the Android entry screen. `flutter test --no-pub test/capture_pair_entry.dart test/first_connection_pair_test.dart` passed 10 cases including all three entry choices and address expansion with injected Android pairing. This does not test a physical camera or an actual sign-in.

## P2 SQL cutover and P3 container contract

The normal server dependency graph no longer includes SQLite. Unit fixtures using dev-only SQLx SQLite remain a cleanup task. The worker image fields and rusqlite adapter are gone. `database: true` requests SQL; no engine selector. Deployed Core URL supplies the private socket or verified TLS endpoint; network deployment requires an independent 32-byte role derivation key. A cluster-wide privileged role broker is installed separately; never run guest SQL through it. Resource inventory now has 60 boundaries after retiring old image and SQLite constraints.

WSL release-path debug build: `unum-server-j9au6v1p` verified readiness, three migration histories including 0066 registry, and isolation. Fresh PG18.7 tests passed for broker, verified TLS, Radar restart, account isolation, million-row load and retirement restart. Compose `unum-p3-fa01c74ed0`: real postgres:18.7 container initialized from repository SQL; core/hub/vault each authenticated via peer as UID 65532, no TCP, no cross-DB CONNECT. Only this fixture was stopped; volumes retained. Kustomize base/S3/PVC and release packaging checked offline. Full stack, Moto restore and real Kubernetes deployment unverified.

## P4 local Compose acceptance — Radar

`tools/runtime-v2-capsules/radar-preview/compose_check.py` with private images `stack-325a025dba` (release Core using the API-only no-web build and separate Chrome image) and official postgres:18.7. `unum-radar-f851a47b21e5`: all three containers ready. Synthetic first account, Radar installed from the repository in an empty DB, real setup POST, one seeded row, Chromium guest iframe via pod_host.js → test host callback → authenticated Core HTTP → JS worker → PostgreSQL. Bookmark, tags and saved filter verified. After stopping and starting both Core and PG, the original session read the same row with saved flag and two tags. Fixture stopped, volumes preserved. This was not the Flutter web client or a browser collection run. No external feeds or real models. 1280×850 Chromium screenshot attached in chat. The earlier log encoding failure was fixed by using ASCII status output in the harness.

Windows script discovery: 260 cases, 7 skipped and one Dart analyzer fixture timeout under concurrent Docker builds. The timed-out case passed independently in 12.23 s. Do not treat the entire suite as a clean run yet.

## Follow-up acceptance: client artifacts and object persistence

Windows x64 native Release in isolated `.tmp/win47b`: desktop verify passed; 51 files, 27 PE dependencies inspected, only unum.exe and envd.exe executables, matching envd SHA-256. No local server, CEF, Chrome, or PostgreSQL. Installer, signing and other native platforms not tested here.

Compose `stack-325a025dba` image pair, PostgreSQL 18.7, local volume `unum-radar-291b63394d90` and isolated Moto S3 `unum-radar-6839efc0ce6a`: real Radar guest bridge + API + SQL, bookmark and tag persistence and byte-for-byte 32 KiB attachment round trip after Core + database restart passed. Both stacks stopped. Pre-create the S3 bucket before starting Core. No public S3 or external sites involved. Windows native stack unit suite 9 passed and 2 skipped. Kubernetes evidence remains offline only.

## Stack and legacy import checks

Removed startup re-import of old capsule objects, without altering stored objects. Linux workspace initially aborted on `waits_for_a_sign_in_that_is_still_being_saved`. Boxing runtime, scoped dispatch and browser open futures fixed the targeted case and the WSL workspace then passed 886, skipped 55 (`p5-workspace2.log`). Subsequent additional dispatch boxing and debug-only stack change need a final full rerun. Windows database test invocation timed out; no repeat of that command. WSL database suite 8/8. No changes to release thread stack.

## P3 kind Kubernetes evidence — PVC and Moto S3

Private Docker Desktop kind v0.30.0 / Kubernetes v1.34.0 single Linux amd64 node, isolated kubeconfig and network. Rendered the repository Kustomize PVC and S3 variants into separate test namespaces, using previously built API-only `stack-325a025dba` images. Per namespace: separate PostgreSQL 18.7 Deployment, ephemeral test CA, server certificate, three restricted database roles, mounted independent Vault and capsule keys. Browser used the repository Localhost seccomp profile (SHA-256 `886ae167646b7e5db381ecf7c31e6de720a8e8da15cf3202fe1f67f424af2b75`), no added capabilities. S3 used a separate Moto 5.2.7 pod with service links disabled.

Both passed initial setup through loopback port-forward, byte-for-byte 32 KiB upload/download, Radar migration, synthetic seeded record, update via real capsule HTTP, and TLS observed for all three role connections. Scaled Core and PostgreSQL down to zero and back up. Verified original session, attachment, saved item and tags; one active store and three unfenced roles in each namespace. All workloads scaled down and node stopped; synthetic volumes retained. Do not publish the local fixture directory or kubeconfig.

RuntimeDefault prevented Chromium from creating its sandbox on this node. Repeated attempts then encountered stale X locks on emptyDir. With the reviewed profile, both browser deployments became ready. Rebuilt `kind-e727-fix` uses Xvfb display allocation and a per-process profile. Rolled out on both; readiness passed with zero effective capabilities, NoNewPrivs=1, Seccomp=2. No unconfined or sandbox-disabled testing. The Kubernetes bundle now includes the reviewed profile and license. 16 packaging and Compose tests passed. Default kindnet does not prove NetworkPolicy enforcement. This trial did not verify signed artifacts, production networking, live S3, cross-cluster restore, or the latest Core source after the prior image build.

## PostgreSQL-only workspace tests

Core, Hub, Vault and worker no longer activate SQLite in the normal or dev dependency graph. The SQLx lockfile can still mention optional drivers; use `cargo tree --locked --workspace -e normal,dev,build` to audit active dependencies. Database tests now use real isolated PostgreSQL. Set `UNUM_TEST_PG_ROOT` to a Linux PostgreSQL 18 `/usr` tree with pg_trgm for `scripts/verify.py`, or run `python3 -B tools/pg-capsule-fixture/workspace.py --root /path/to/usr -- cargo test --locked --workspace --no-fail-fast`. Never point at a deployment. The launcher generates a private peer-only cluster, uses an unprivileged test database creator and keeps its data in target (allow ~8 GiB per full run) for inspection. The Linux test wrapper uses a 16 MiB test-thread stack, matching debug worker headroom. The sign-in wait stress case overflowed with the smaller default after switching all fixtures to PG. No change to the release stack.

WSL PG 18.7 `unum-workspace-qqi8fowm`: 880 passed / 54 ignored, clean shutdown. Seven additional tests under `unum-workspace-7l9288ca` passed (managed roles, TLS/SCRAM, Radar and restart, owner isolation, 1M rows, retirement recovery and Connect upgrade). An earlier shutdown exceeded 60s during checkpoint, subsequently verified clean without a second stop request. Fixture now waits up to 600s. `cargo clippy --locked --workspace --all-targets -- -D warnings` passed on WSL. Production tests and deployment artifacts from earlier phases must be rechecked against final source.

## Authentication and migration checks after test cutover

WSL: the multi-account upgrade/restart and isolation checks passed, PostgreSQL-backed Connect restore simulation passed 30/30, and mock OIDC passed setup, mixed sign-in, opt-in auto-signup, suspension, restart and replay. Windows script discovery: 236 passed, 25 skipped (including 18 PostgreSQL-dependent cases covered separately in WSL). The new CI job for these tests has not run on a hosted runner. No external model calls or production accounts. A negative test for a SQLite URL remains intentional. Flutter's independent device-local draft cache is not a server store.

## Follow-up release-mode API images

Built fresh Docker Desktop images `stack-48e0ba8c17` after the PostgreSQL-only test and Connect changes, including the Xvfb fix. `unum-radar-cba37328c6ab` (volume) and `unum-radar-e4494f26247f` (Moto S3) both passed Radar UI → Core → PostgreSQL, saved tags, restart and binary attachment comparisons, then stopped. These are local API-only images, not release artifacts. Earlier Kubernetes results used the previous server image. Windows script discovery now passes 236 cases with 25 skips; the separate 30-case PG regression is required in CI. Local Kubernetes was stopped, not deleted. No operations on existing clusters.

Kubernetes repeat on the same isolated kind node with new namespaces `lab-pvc-v2e727` and `lab-s3-v2e727` used both `stack-48e0ba8c17` images with the reviewed Localhost seccomp profile. Both passed three-service TLS, authenticated Radar setup and write, Core and PG restart, saved tags, session and 32 KiB object round trip. Scaled both namespaces down and stopped the node. No NetworkPolicy enforcement claim.
