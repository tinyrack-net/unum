export class InputError extends Error {}

export async function setup(db) {
  await db.migrate(1, `CREATE TABLE items (
    id text PRIMARY KEY, source text NOT NULL, title text NOT NULL,
    link text NOT NULL, summary text NOT NULL, saved boolean NOT NULL,
    tags jsonb NOT NULL, collected bigint NOT NULL
  )`);
  return {ok:true};
}

function unescapeXml(text) {
  const named = {amp:'&', lt:'<', gt:'>', quot:'"', apos:"'", nbsp:' '};
  return text.replace(/&(amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#x[\da-fA-F]{1,6});/g, (_, key) => {
    if (key[0] !== '#') return named[key];
    const n = key[1] === 'x' ? parseInt(key.slice(2), 16) : Number(key.slice(1));
    return n > 0 && n <= 0x10ffff && !(n >= 0xd800 && n <= 0xdfff) ? String.fromCodePoint(n) : '�';
  });
}

function clip(text, size) {
  return text.slice(0, size).replace(/[\ud800-\udbff]$/, '');
}

// Streaming RSS/Atom subset. Retain only short field prefixes, not large comments,
// embedded article bodies or the full XML document. Never expand external entities.
function feedParser(source) {
  const items = new Map(), stack = [];
  const fields = new Set(['title','link','guid','id','summary','description','content','encoded']);
  let pending = '', endMarker = '', root = '', record, depth, field, value;
  function append(text) {
    if (field && value.length < 8192) value += text.slice(0, 8192 - value.length);
  }
  function finishItem() {
    const title = clip(record.title || '', 300);
    const key = record.guid || record.id || record.link || title;
    if (!key) return;
    const id = JSON.stringify([source, clip(key, 480)]);
    const link = /^https?:\/\//i.test(record.link) ? clip(record.link, 1024) : '';
    const summary = clip(record.summary || record.description || record.content || record.encoded || '', 640);
    items.set(id, {id, source, title:title || link || key.slice(0, 100), link, summary});
  }
  function close(name) {
    if (stack.pop() !== name) throw Error('Invalid XML');
    if (record && stack.length === depth && field) {
      const text = unescapeXml(value).replace(/<[^<>]*>/g, ' ').replace(/\s+/g, ' ').trim();
      if (text && !record[field]) record[field] = text;
      field = null;
    } else if (record && stack.length < depth) {
      finishItem();
      record = null;
    }
  }
  function tag(raw) {
    const match = /^<(\/?)([\w:.-]+)/.exec(raw);
    if (!match) throw Error('Invalid tag');
    const name = match[2], local = name.split(':').pop().toLowerCase();
    if (match[1]) return close(name);
    if (!stack.length) {
      if (root || !['rss','feed','rdf'].includes(local)) throw Error('Not a feed');
      root = local;
    }
    stack.push(name);
    if (stack.length > 128) throw Error('Too deeply nested');
    if (!record && local === (root === 'feed' ? 'entry' : 'item')) {
      record = Object.create(null);
      depth = stack.length;
    } else if (record && stack.length === depth + 1 && fields.has(local)) {
      field = local;
      value = '';
      if (local === 'link') {
        const href = /\shref\s*=\s*(["'])(.*?)\1/i.exec(raw);
        const rel = /\srel\s*=\s*(["'])(.*?)\1/i.exec(raw);
        if (href && (!rel || rel[2] === 'alternate')) record.link = unescapeXml(href[2]);
      }
    } else append(' ');
    if (raw.endsWith('/>')) close(name);
  }
  function write(chunk) {
    pending += chunk;
    let i = 0;
    while (i < pending.length) {
      if (endMarker) {
        const end = pending.indexOf(endMarker, i);
        const stop = end < 0 ? Math.max(i, pending.length - endMarker.length + 1) : end;
        if (endMarker === ']]>') append(pending.slice(i, stop));
        i = stop;
        if (end < 0) break;
        i += endMarker.length;
        endMarker = '';
      } else if (pending[i] !== '<') {
        const end = pending.indexOf('<', i);
        const stop = end < 0 ? pending.length : end;
        append(pending.slice(i, stop));
        i = stop;
      } else if (pending.startsWith('<!--', i)) {
        endMarker = '-->'; i += 4;
      } else if (pending.startsWith('<![CDATA[', i)) {
        endMarker = ']]>'; i += 9;
      } else if (pending.startsWith('<?', i)) {
        endMarker = '?>'; i += 2;
      } else {
        const end = pending.indexOf('>', i);
        if (end < 0) break;
        tag(pending.slice(i, end + 1));
        i = end + 1;
      }
    }
    pending = pending.slice(i);
    if (pending.length > 65536) throw Error('Oversized tag');
  }
  return {write, finish() {
    if (!root || pending || endMarker || stack.length) throw Error('Truncated feed');
    return Array.from(items.values());
  }};
}

async function download({id, url}, fetchFeed) {
  const result = {id, ok:false, count:0, inserted:0, bytes:0, status:0};
  try {
    const response = await fetchFeed(url);
    result.status = response.status;
    if (!response.ok || response.status === 206) {
      result.error = `HTTP ${response.status}`;
      await response.body?.cancel();
      return {result, items:[]};
    }
    const parser = feedParser(id), decoder = new TextDecoder('utf-8', {fatal:true});
    for await (const bytes of response.body) {
      result.bytes += bytes.byteLength;
      parser.write(decoder.decode(bytes, {stream:true}));
    }
    parser.write(decoder.decode());
    const length = response.headers.get('content-length');
    if (length && !response.headers.get('content-encoding') && Number(length) !== result.bytes) throw Error('Truncated');
    const items = parser.finish();
    result.count = items.length;
    result.ok = true;
    return {result, items};
  } catch {
    result.error ??= 'Feed unavailable, malformed or truncated';
    return {result, items:[]};
  }
}

export async function collect({sources}, ctx) {
  if (!Array.isArray(sources) || !sources.length || sources.some(s =>
    typeof s?.id !== 'string' || !s.id.trim() || s.id.includes('\0') ||
    typeof s.url !== 'string' || !/^https?:\/\//i.test(s.url))) throw new InputError('Invalid sources');
  // Finish or cancel every stream before the first SQL operation.
  const origins = new Set(sources.map(s => new URL(s.url).origin));
  for (const origin of origins) {
    if (ctx.permissions.network(origin) === 'deny') throw Error('Feed origin denied');
  }
  const batches = [];
  for (const source of sources) batches.push(await download(source, ctx.fetch ?? globalThis.fetch));
  const round = (await ctx.storage.get('round') ?? 0) + 1;
  let inserted = 0;
  for (const {result, items} of batches) {
    for (const item of items) {
      result.inserted += await ctx.db.execute(`INSERT INTO items
        (id, source, title, link, summary, saved, tags, collected)
        VALUES ($1,$2,$3,$4,$5,false,$6,$7) ON CONFLICT (id) DO NOTHING`,
        [item.id, item.source, item.title, item.link, item.summary, [], round]);
    }
    inserted += result.inserted;
  }
  await ctx.storage.set('round', round);
  const results = batches.map(batch => batch.result);
  return {ok:true, round, inserted, failed:results.filter(r => !r.ok).length, results};
}

const columns = 'id, source, title, link, summary, saved, tags';
export async function search({q = '', saved = '', tag = ''}, ctx) {
  const filters = [], args = [];
  if (q) {
    args.push('%' + q.replace(/[\\%_]/g, '\\$&') + '%');
    filters.push('(title ILIKE $1 OR summary ILIKE $1)');
  }
  if (saved !== '') {
    if (!['true','false','1','0'].includes(String(saved))) throw new InputError('Invalid saved filter');
    filters.push(`saved = $${args.push(saved === true || saved === 'true' || saved === '1')}`);
  }
  if (tag) filters.push(`tags @> $${args.push([tag])}`);
  const where = filters.length ? ' WHERE ' + filters.join(' AND ') : '';
  const items = await ctx.db.query(`SELECT ${columns} FROM items${where} ORDER BY collected DESC, id LIMIT 100`, args);
  return {ok:true, items, round:await ctx.storage.get('round') ?? 0};
}

export async function update({id, saved, tags}, ctx) {
  if (typeof id !== 'string' || !id || typeof saved !== 'boolean' || !Array.isArray(tags) || tags.length > 20 ||
      tags.some(t => typeof t !== 'string' || t.length > 64 || t.includes('\0'))) throw new InputError('Invalid item');
  const clean = [...new Set(tags.map(t => t.trim()).filter(Boolean))];
  const changed = await ctx.db.execute('UPDATE items SET saved = $1, tags = $2 WHERE id = $3', [saved, clean, id]);
  if (!changed) throw new InputError('Unknown item');
  return {ok:true, item:await ctx.db.one(`SELECT ${columns} FROM items WHERE id = $1`, [id])};
}
