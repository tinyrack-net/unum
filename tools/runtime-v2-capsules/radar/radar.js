export class InputError extends Error {}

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
  let truncated = false;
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
    if (items.size >= 100) { truncated = true; return; }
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
  return {write, get truncated() { return truncated; }, finish() {
    if (!root || pending || endMarker || stack.length) throw Error('Truncated feed');
    return Array.from(items.values());
  }};
}

async function download({id, url}, fetchFeed) {
  const result = {id, ok:false, count:0, bytes:0, status:0};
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
    result.truncated = parser.truncated;
    result.ok = true;
    return {result, items};
  } catch {
    result.error ??= 'Feed unavailable, malformed or truncated';
    return {result, items:[]};
  }
}

export async function collect({sources}, ctx) {
  if (!Array.isArray(sources) || !sources.length || sources.length > 4 || sources.some(s =>
    typeof s?.id !== 'string' || !s.id.trim() || s.id.length > 64 || s.id.includes('\0') ||
    typeof s.url !== 'string')) throw new InputError('Invalid sources');
  const origins = new Set(sources.map(({url}) => {
    let parsed;
    try { parsed = new URL(url); } catch { throw new InputError('Invalid feed URL'); }
    if (parsed.protocol !== 'https:' || parsed.username || parsed.password) throw new InputError('Invalid feed URL');
    return parsed.origin;
  }));
  for (const origin of origins) {
    if (ctx.permissions.network(origin) === 'deny') throw Error('Feed origin denied');
  }
  const results = [], items = [];
  for (const source of sources) {
    const batch = await download(source, ctx.fetch ?? globalThis.fetch);
    results.push(batch.result);
    // Share the 128 KiB response budget across feeds, reserving room for metadata.
    let remaining = 120 * 1024 / sources.length;
    const encoder = new TextEncoder();
    for (const item of batch.items) {
      remaining -= encoder.encode(JSON.stringify(item)).length + 1;
      if (remaining < 0) {
        batch.result.truncated = true;
        break;
      }
      items.push(item);
    }
  }
  return {ok:true, items, failed:results.filter(r => !r.ok).length, results};
}

export async function search({sources, q = ''}, ctx) {
  if (typeof q !== 'string' || q.length > 120) throw new InputError('Invalid query');
  const batch = await collect({sources}, ctx);
  const term = q.trim().toLowerCase();
  batch.items = batch.items.filter(({title, summary}) =>
    title.toLowerCase().includes(term) || summary.toLowerCase().includes(term));
  return batch;
}
