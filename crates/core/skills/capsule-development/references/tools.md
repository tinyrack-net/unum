Declared tools follow normal tool policy. This does not authorize the view backend to call Unum tools; that requires personal data access. Changes are immediate; pass revision from the last read to detect conflicts. Private storage survives edits. Never put secrets in source or storage.

<!-- requires: capsule_info -->
capsule_info takes capsule and returns paths and revision.

<!-- requires: capsule_create -->
capsule_create takes a short ASCII identifier.

<!-- requires: capsule_save -->
capsule_save accepts a manifest and view together. Use revision 0 for creation. Requires an interactive, non-delegated owner turn.

<!-- requires: capsule_write -->
capsule_write takes capsule, relative path and content.

<!-- requires: capsule_edit -->
capsule_edit takes capsule, relative path, unique oldText and newText.

<!-- requires: capsule_delete_file -->
capsule_delete_file removes one relative path as an edit, not permission to delete the capsule.

<!-- requires: capsule_delete -->
capsule_delete permanently removes the capsule, private data, history and ID rules. Requires exact revision and generation and an interactive, non-delegated owner turn.

<!-- requires: capsule_list -->
capsule_list with library:true includes revision and generation.

Write lib/math.js: export const twice = x => x * 2;
Write tools/main.js: import {twice} from '../lib/math.js'; export default async ({x},ctx) => twice(x);
Write tests.js: test('double',()=>assert(result===6));
Write capsule.json: {"tools":{"double":{"description":"Double x","entry":"tools/main.js","export":"default","inputSchema":{"type":"object","properties":{"x":{"type":"number"}},"required":["x"],"additionalProperties":false},"tests":"tests.js"}}}

Use multiple tools or named exports. Only relative .js imports within this capsule; no packages or host files. Each tool declares its own optional read (attachment IDs), write (output names), fetch (objects with url, methods e.g. ["GET"], optional Vault credential UUID). For agent tools, Vault-authenticated fetch checks `capsule:credential` instead of `capsule:personal`. Normal `fetch` permission and declared scope checks still apply. Neither `unum.call` nor refresh can use Vault credentials. Never infer approval. ctx provides DB (SQLite), files, fetch, console and shared storage.get/set. Each entry in capsule.json tools can declare calls (exact names, no wildcards). Use ctx.tools.search({query:'...'}) for metadata. Never override calls at invocation. No cycles; nested capsules use their own declarations. Scheduled calls must be permitted without interaction.

<!-- requires: env_list -->
Example with "calls":["env_list"]: export default async (_,ctx) => (await ctx.tools.call('env_list',{})).length;

<!-- requires: capsule_validate -->
capsule_validate checks module loading and refresh declarations.

<!-- requires: dry_run -->
dry_run takes capsule, tool, args, mock inputs, responses, storage and tool_results. Check error, tests and trace.

<!-- requires: runtime_run -->
runtime_run takes capsule, tool and args for live runs. Legacy script.json uses runtime_run with capsule and no tool.

Expose a tool to the capsule's own page only with `"view":true` in that tool definition. Validate inputSchema; keep the tool entry private. `unum.call` accepts an object, returns only the result, and uses the view's revision and generation. Limits: 64 KiB request body, 128 KiB response, Auto policy only. Supports local SQL/KV, declared public HTTPS GET scopes (no headers, credentials or binary, 1 MiB per response), and declared personal operations allowed by view policy. No direct browser, shell, Vault, Files grants or nested capsule calls. No `refresh` declaration required. Never expose arbitrary tool or URL proxies.

Automatic refresh: a capsule with a view can run one of its own tools each time it is opened. Add beside tools in capsule.json: "refresh":{"tool":"collect","args":{},"minIntervalSeconds":60}. args must match the tool's inputSchema; the interval is 0-86400 seconds (default 60). There is no separate Refresh switch. Global Run and any required `fetch` or Personal data permissions must resolve to Allow. Nested tools are checked at dispatch. Run Ask stops unattended refresh even after the owner approves the view revision. The run is unattended with the normal limits (256 calls, 600 s). It cannot use Vault credentials, file grants, uploads, downloads, code entry or interactive assistance, and leaving the declared origins stops it. Any website dialog, even a dismissed alert, stops refresh as needs_attention without committing capsule data. Do not retry the interrupted action. Store results with ctx.storage or ctx.DB in one final step; if a view writes meanwhile, the refresh result is dropped. When the site shows a sign-in page, throw Error('LOGIN_REQUIRED https://www.example.com/login') so the owner can sign in again; other error text is not shown. Render any needed status and recovery controls yourself; the host does not display them.

<!-- requires: browser_tabs browser_open -->
For browser tools include "browser":{"profile":"PROFILE_ID","origins":["https://www.example.com"]} in refresh. browser is required if the tool or any capsule it calls uses browser_* tools: list every exact https origin (max 8), no paths or wildcards. profile is the required profile ID (UUID) from browser_tabs, never its name; pass the same ID as profile in every browser_* call of the tool, e.g. ctx.tools.call('browser_open',{profile:'PROFILE_ID',url}). There is no default profile. As in chat, one navigation cannot redirect to another origin even if both are listed; open the final address.

<!-- requires: browser_blockers browser_wait browser_resolve -->
Optional `refresh.browser.blockers` is part of the refresh declaration. Example:
```json
[{"type":"loading","action":"wait","timeoutMs":5000},{"type":"modal","message":"Report unavailable","button":"Close","action":"dismiss","onResolved":"report_error"}]
```
Declare the tool names in `calls`. `browser_blockers({profile})` reads untrusted layers; `browser_wait({profile,clear:true})` waits without clicking. Only a loading rule can request a bounded wait (1-30000 ms). `browser_resolve({profile,id,ref})` requires a matching declared DOM modal rule in refresh: exact message and button, no patterns. Never guess a button, handle native dialogs or challenges, or retry the interrupted operation. Dismissal is not success: it ends refresh with `needs_attention` and discards staged capsule writes, even if caught by JS. Leaving blocking UI unresolved or closing a blocked tab does not authorize saving. Profile and owner restrictions still apply.
