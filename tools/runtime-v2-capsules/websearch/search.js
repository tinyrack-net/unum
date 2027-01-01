const providers = [
  ['Google', 'https://www.google.com/search?q=', '#search a[href] h3, #rso a[href] h3'],
  ['DuckDuckGo', 'https://html.duckduckgo.com/html/?q=', 'a.result__a, a[data-testid="result-title-a"]'],
  ['Naver', 'https://search.naver.com/search.naver?query=', 'a.news_tit, a.title_link, a.link_tit, a.api_txt_lines.total_tit, a.title_area, a .sds-comps-text-type-headline1']
];

function safeUrl(value) {
  const u = value && URL.parse(value);
  if (!u || u.protocol !== 'https:' || u.username || u.password || u.port || u.href.length > 2048) return null;
  u.hash = '';
  return u;
}

function destination(href) {
  let u = safeUrl(href);
  if (!u) return null;
  if (u.hostname === 'www.google.com' && u.pathname === '/url') {
    u = safeUrl(u.searchParams.get('q') || u.searchParams.get('url'));
  } else if (['duckduckgo.com', 'html.duckduckgo.com'].includes(u.hostname) && /^\/l\/?$/.test(u.pathname)) {
    u = safeUrl(u.searchParams.get('uddg'));
  } else if (u.hostname === 'search.naver.com' && u.pathname === '/p/crd/rd') {
    u = safeUrl(u.searchParams.get('u'));
  }
  if (!u || /^(www\.google\.com|(?:html\.)?duckduckgo\.com|search\.naver\.com)$/.test(u.hostname)) return null;
  for (const key of [...u.searchParams.keys()]) {
    if (/^(utm_.*|gclid|fbclid)$/i.test(key)) u.searchParams.delete(key);
  }
  return u.href;
}

const clean = text => (text || '').replace(/\s+/g, ' ').trim();

async function visit(ctx, url, read) {
  const tab = 'ws' + Math.random().toString(36).slice(2, 14);
  const page = await ctx.browser.open({profile:'search', tab, url});
  try {
    const final = safeUrl(/^URL: ([^\r\n]+)/m.exec(page.openingSnapshot)?.[1]);
    if (!final || final.origin !== new URL(url).origin) return {error:'unexpected_navigation'};
    return await read(page, final.href);
  } finally {
    await page.close();
  }
}

async function section(ctx, query, [provider, base, selector], limit, naverSection) {
  const scope = provider === 'Naver' ? naverSection : null;
  const suffix = scope ? '&where=' + ({all:'nexearch', blog:'blog', news:'news'})[scope] : '';
  const data = await visit(ctx, base + encodeURIComponent(query) + suffix, async page => {
    const doc = await page.document();
    if (doc.querySelector('#captcha, form#challenge-form, #anomaly-modal')) return {error:'challenge'};
    const results = [];
    const seen = new Set();
    for (const node of doc.querySelectorAll(selector)) {
      let a = node;
      while (a && !a.getAttribute('href')) a = a.parentElement;
      const url = destination(a?.getAttribute('href'));
      const title = clean(node.textContent).slice(0, 240);
      if (!url || !title || seen.has(url)) continue;
      seen.add(url);
      results.push({position:results.length + 1, title, url});
      if (results.length === limit) break;
    }
    return results.length ? {results} : {error:'no_results'};
  });
  return {provider, scope, results:[], ...data};
}

function merge(sections) {
  const byUrl = new Map();
  for (const {provider, results} of sections) {
    for (const {position, title, url} of results) {
      if (!byUrl.has(url)) byUrl.set(url, {url, title, sources:[], score:0});
      const row = byUrl.get(url);
      row.sources.push({provider, position});
      row.score += 1 / (60 + position);
    }
  }
  return [...byUrl.values()].sort((a,b) => b.score - a.score)
    .map(({score, ...row}, i) => ({rank:i + 1, ...row}));
}

async function article(page, finalUrl) {
  // The shallow projection may omit iframe hosts. Resolve against scoped rows.
  let doc;
  let scope = 'main';
  if (await page.exists('iframe#mainFrame', {deep:true})) {
    scope = 'iframe#mainFrame';
    try {
      doc = await (await page.frame(scope)).document();
    } catch {
      // Missing, opaque, ambiguous or stale: never use the outer shell instead.
      return {finalUrl, scope, error:'frame_unavailable'};
    }
  } else {
    doc = await page.document();
  }
  const root = doc.querySelector('.se-main-container') || doc.querySelector('#postViewArea') ||
    doc.querySelector('article') || doc.querySelector('main') || doc.querySelector('[role="main"]');
  const text = clean(root?.textContent);
  return text ? {finalUrl, scope, text:text.slice(0, 4000), truncated:text.length > 4000}
    : {finalUrl, scope, error:'no_article'};
}

export default async function search({
  query, engines = ['google', 'duckduckgo'], naverSection = 'all', limit = 5, openRanks = []
}, ctx) {
  const selected = Array.isArray(engines) && engines.map(id => providers.find(([name]) => name.toLowerCase() === id));
  if (!selected || !selected.length || selected.includes(undefined) || new Set(engines).size !== engines.length ||
      !['all', 'blog', 'news'].includes(naverSection) || !Number.isInteger(limit) || limit < 1 || limit > 10)
    throw Error('Invalid search options');
  if (typeof query !== 'string' || !query.trim() || query.length > 300 ||
      !Array.isArray(openRanks) || openRanks.length > 3 || new Set(openRanks).size !== openRanks.length ||
      openRanks.some(n => !Number.isInteger(n) || n < 1 || n > 30)) throw Error('Invalid search input');
  const sections = [];
  for (const provider of selected) sections.push(await section(ctx, query.trim(), provider, limit, naverSection));
  const ranked = merge(sections);
  const opened = [];
  for (const rank of openRanks) {
    const hit = ranked[rank - 1];
    opened.push(hit ? {rank, url:hit.url, ...await visit(ctx, hit.url, article)} : {rank, error:'rank_missing'});
  }
  return {sections, ranked, opened};
}
