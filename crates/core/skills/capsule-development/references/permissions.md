# Capsule permissions

Add `permissions` beside `tools` in `capsule.json`. Request only what is needed:

```json
{"permissions":{
  "tools":["notes_search"], "network":["tls://mail.example.com:465"],
  "credentials":{"mail":{"title":"Mail login","kind":"login","origins":["tls://mail.example.com:465"],"fields":["username","password"]}},
  "environments":["workstation"], "profiles":["work"]
}}
```

The request also includes the union of all tool `calls` and `fetch` origins. Use exact tool names and origins, not wildcards. Declared capabilities inherit the global policy unless the owner sets a capsule override. Under Allow all a newly declared origin can be used immediately. Removing an override restores live inheritance. The caller’s agent profile is separate. Run does not bind aliases or credentials. Views and refresh cannot answer approval prompts. A persistent origin approval covers the entire exact origin, including writes, not Vault destinations.

`ctx.permissions.tool(name)` and `ctx.permissions.network(origin)` synchronously return `allow`, `ask` or `deny` (also for undeclared targets). Lookups never prompt. In interactive agent tools, stop only on `deny`; for `ask` perform the operation normally so Unum can request approval. Never retry a refusal. `hasTool(name)` and `hasNetwork(origin)` are true only for `allow`; use them for noninteractive work such as refresh or views. Check account links separately with `ctx.permissions.hasCredential(alias)`. `ctx.vault.get('mail')` returns opaque fields, not secrets. Use the same APIs on `env` in `server.js`. Network and credential grants are independent. Credential origins are optional ranking hints. Only the owner can approve a binding and its destinations, separately from the manifest. See [sockets](backend.md#tcp-sockets).

<!-- requires: notes_search -->
Use `env.UNUM.search({query:'notes'})` for discovery and `env.UNUM.call('notes_search',{query:'travel'})` for an approved tool. Never proxy arbitrary calls from the page. Validate input, return only necessary fields and use POST for mutations. External effects survive failure or revocation; never retry uncertain writes.

For authenticated fetch use `ctx.vault.ref(alias, field)` (or `env.vault` in server.js POST handlers) and tagged `ctx.vault.compose` for prefixes. Set the header explicitly. For bodies use `vault.json` or `vault.form` on the same Vault object and specify Content-Type. A URL grant never injects credentials. Only send to a trusted bound HTTPS origin. These references do not work in frontend code.
