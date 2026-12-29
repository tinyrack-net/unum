Never put credentials in source. Run does not grant access to personal data or Vault credentials. Show just the fields needed. Treat external effects as irreversible.

- View access follows global capsule rules. An approved or Auto view still needs `fetch` to resolve to Allow for backend `fetch(url)` (public HTTPS GET JSON only, 32 KiB); Personal data must resolve to Allow for owner-only `env.UNUM.search({query})` and `env.UNUM.call(name,args)`. Limits match chat: 256 calls and 600 s per run, 256 KiB arguments, 8 MiB per response, 64 MiB total, 64 fetches. Only the enabled personal subset returned by the backend is available, not the chat catalog. Use exact names. POST only: note mutations (id + revision for delete), project renames, capsule storage changes and remote MCP calls. Only enabled Auto tools. Never expose a generic tool proxy. Validate requests, minimize returned data, never write on load or retry uncertain writes. External effects survive failures and revocation. Browser JS cannot access env directly but can initiate POSTs. No public execution with personal access.

<!-- requires: notes_search -->
Example: `env.UNUM.search({query:'notes'})` returns matching names. `env.UNUM.call('notes_search',{query:'travel'})` requires independent view authorization.

- Fresh data on every opening does not belong in the view backend: GET is read-only and views never get browser tools. Declare a `refresh` tool instead, see [tools](tools.md).
