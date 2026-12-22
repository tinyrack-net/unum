SQLite is `env.DB`. GET cannot create tables, even on first open. Use a versioned KV marker and an empty response before initialization. In a POST handler:

```js
const { DB, storage } = env;
if (!await storage.get('schema1')) {
  await DB.prepare('CREATE TABLE IF NOT EXISTS entries(id INTEGER PRIMARY KEY, label TEXT NOT NULL, amount INTEGER NOT NULL)').run();
  await storage.set('schema1', true);
}
await DB.prepare('INSERT INTO entries(label, amount) VALUES (?,?)').bind(label, amount).run();
```

For both GET and POST after writes:
```js
if (!await storage.get('schema1')) return Response.json({items:[], total:0});
const {results:items} = await DB.prepare('SELECT * FROM entries ORDER BY id DESC LIMIT 50').all();
const {total} = await DB.prepare('SELECT COALESCE(SUM(amount),0) AS total FROM entries').first();
return Response.json({items,total});
```
One statement per prepare. Validate numbers before binding. Successful POST commits SQL and KV together; SQL errors discard local writes. Do not catch a missing-table error as initialization. No explicit transactions. SQLite image and KV each have a 256 KiB limit. Store integer amounts, not localized strings.
