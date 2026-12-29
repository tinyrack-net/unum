# Capsule permissions

Add `permissions` beside `tools` in `capsule.json`. Request only what is needed:

```json
{"permissions":{
  "tools":["notes_search"], "network":["tls://mail.example.com:465"],
  "credentials":{"mail":{"title":"Mail login","kind":"login","origin":"tls://mail.example.com:465"}},
  "environments":["workstation"], "profiles":["work"]
}}
```

The request also includes the union of all tool `calls` and `fetch` origins. Use exact tool names and origins, not wildcards. The owner approves access and binds aliases in the capsule UI. Saving edits or allowing agent Run grants nothing. All entries share approved grants, including the view backend and refresh. Agent Run gates only agent execution.

`ctx.permissions.tool(name)` and `ctx.permissions.network(origin)` synchronously return `allow`, `ask` or `deny` (also for undeclared targets). Lookups never prompt. In interactive agent tools, stop only on `deny`; for `ask` perform the operation normally so Unum can request approval. Never retry a refusal. `hasTool(name)` and `hasNetwork(origin)` are true only for `allow`; use them for noninteractive work such as refresh or views. Check account links separately with `ctx.permissions.hasCredential(alias)`. `ctx.vault.get('mail')` returns opaque fields, not secrets. Use the same APIs on `env` in `server.js`. Network and credential grants are independent. See [sockets](backend.md#tcp-sockets).

<!-- requires: notes_search -->
Use `env.UNUM.search({query:'notes'})` for discovery and `env.UNUM.call('notes_search',{query:'travel'})` for an approved tool. Never proxy arbitrary calls from the page. Validate input, return only necessary fields and use POST for mutations. External effects survive failure or revocation; never retry uncertain writes.
