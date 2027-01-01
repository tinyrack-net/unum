## Capsule storage

Use storage.get/set for JSON KV. Declare a database only when you need SQL. Core provides an isolated PostgreSQL schema per owner, capsule generation and account scope. Never request database credentials or role names. Unsaved previews cannot use an installed store.

### Native PostgreSQL

With `"database":true` at the top level of capsule.json, use `env.db` in server.js or `ctx.db` in an installed tool. Complete external requests, stream consumption and approvals **before** SQL. GET is read-only. For setup, use a separate POST containing only migrations, one CREATE TABLE or CREATE INDEX per consecutive version starting at 1. Reusing the same version requires identical normalized SQL.

```js
await env.db.migrate(1, 'CREATE TABLE entries (id text primary key, label text not null)');
```

In a later POST or tool:

```js
await ctx.db.transaction(async db => {
  await db.execute('INSERT INTO entries(id,label) VALUES($1,$2) ON CONFLICT(id) DO UPDATE SET label=excluded.label', [id, label]);
  await ctx.storage.set('last', id);
});
const item = await ctx.db.one('SELECT id,label FROM entries WHERE id=$1', [id]);
```

`query` returns an array, `one` a row or null, `execute` the affected count. Use `for await (const row of ctx.db.iterate(sql, params))` for large results, one cursor at a time. Use aliases for duplicate columns, cast precise numeric values to text before returning to JS. Bind values; use local unqualified identifiers. JOIN, CTE, UPSERT and JSON are supported within the checked subset; no raw session commands, extensions, functions or role management. No nested callbacks. Local writes remain provisional until successful completion. Do not retry an unconfirmed commit. A thrown callback rolls back its local savepoint, but a database fault invalidates the whole execution.
