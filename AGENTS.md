# Unum

Use a dedicated branch and worktree. Preserve other runs, locks and changes.
Never deploy, publish, reset data, run scripts/dev-deploy.sh or change localhost:7000
without explicit approval. A release can trigger production rollout.

## Safety

- Users own their environments. Never provision, restart, reset, back up or destroy them.
  Unlink only revokes pairing. Shell access and device sharing require local consent.
- Keep one server and one replica. Never mount a container runtime socket. Route
  environment operations through env-hub. No required local writes in external mode.
- Keep owner isolation. Vault alone handles credential values; browser sign-in is
  origin-scoped. Never expose credentials, model keys or existing session tokens.
- Agent and capsule backend JS runs in disposable runtime children. The parent
  authorizes each host call. Process isolation is not an OS security boundary.
- Keep capsule screens isolated and unprivileged. Bind the bridge to the exact view,
  session and revision. Revoke on navigation or disposal. Deny overrides prior approval;
  Ask binds the exact revision; inherited Allow is standing consent, not a source grant.
  Separate Internet, personal data and Vault access. Never replay uncertain writes.
- Keep previews inert. Only explicitly approved attachment snapshots may execute
  in the isolated viewer. Preserve the offline file_preview exception for agent drafts only.
- Preserve operating data. Use current protocol types in crates/proto, not fallbacks.
  Apply forward-only SQLx migrations. No production data, replicas or cutovers without approval.
- Only server infrastructure captures capsule screens and HTML thumbnails.
  Client WebViews display user-facing content; never delegate capture to them.
- Ignore incidental proxy headers. Authenticate strictly and never interpret
  a failed status read as lack of support or withdrawal of consent.
- Read project instructions and skills from the paired environment, not stored copies.
  MCP tools are account-global. Keep agent prompts about capabilities, not strategies.

## Verification

- Start with `python scripts/verify.py test --plan --why`. Iterate with `--iterate`;
  finish with scoped tests plus affected security, storage, contracts and platforms.
  Report gaps. Use private fixtures only; see [README](README.md#development).
- Use mock LLMs. For authorized live checks read `.agents/skills/live-model-testing/SKILL.md`.
- Verify actual UI states with [capture](scripts/ui/README.md); inspect desktop/mobile,
  light/dark. Use only the dedicated unum_test emulator. No WSL guest checks by default.
- Use the shared tinyrack_ui components and settings framework. Fix design-system
  defects upstream, never locally. Run `python scripts/ui_check.py --strict`.
  Update all three ARB locales together. Use Unum, Vault and capsule terminology.
