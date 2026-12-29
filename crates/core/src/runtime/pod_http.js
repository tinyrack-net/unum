// Text-only Workers subset: repeatable body reads, no streams or network fetch.
class Headers extends Map {
    constructor(init = {}) {
        super();
        for (const [key, value] of init[Symbol.iterator] ? init : Object.entries(init)) {
            this.append(key, value);
        }
    }
    get(key) { return super.get(String(key).toLowerCase()) ?? null; }
    has(key) { return super.has(String(key).toLowerCase()); }
    delete(key) { return super.delete(String(key).toLowerCase()); }
    set(key, value) { super.set(String(key).toLowerCase(), String(value).trim()); }
    append(key, value) {
        this.set(key, this.has(key) ? this.get(key) + ', ' + value : value);
    }
}

// Only root-relative paths and absolute HTTP(S) URLs; no path normalization.
const origin = 'https://pod.invalid';
function queryPart(value) {
    const text = value.replace(/\+/g, ' ');
    try { return decodeURIComponent(text); } catch { return text; }
}
class URL {
    constructor(input) {
        const url = String(input);
        this.href = url.startsWith('/') ? origin + url : url;
        const match = /^https?:\/\/[^/?#]+([^?#]*)(\?[^#]*)?/i.exec(this.href);
        if (!match) throw new TypeError('Expected a capsule path or HTTP URL');
        this.pathname = match[1] || '/';
        this.search = match[2] || '';
        const pairs = this.search.slice(1).split('&');
        this.searchParams = { get(name) {
            for (const pair of pairs) {
                if (!pair) continue;
                const key = pair.split('=', 1)[0];
                if (queryPart(key) === String(name)) return queryPart(pair.slice(key.length + 1));
            }
            return null;
        }};
    }
    toString() { return this.href; }
}

const plain = 'text/plain; charset=utf-8';
class Body {
    constructor(body, headers) {
        this.body = String(body ?? '');
        this.headers = new Headers(headers);
        if (body != null && !this.headers.has('content-type')) this.headers.set('content-type', plain);
    }
    async text() { return this.body; }
    async json() { return JSON.parse(this.body); }
}
class Request extends Body {
    constructor(input, init = {}) {
        const source = input instanceof Request ? input : {url: String(input)};
        super(init.body ?? source.body, init.headers ?? source.headers);
        this.url = new URL(source.url).href;
        this.method = String(init.method ?? source.method ?? 'GET').toUpperCase();
    }
}
class Response extends Body {
    constructor(body, init = {}) {
        super(body, init.headers);
        this.status = Number(init.status ?? 200);
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    static json(value, init = {}) {
        const headers = new Headers(init.headers);
        if (!headers.has('content-type')) headers.set('content-type', 'application/json');
        return new Response(JSON.stringify(value), {...init, headers});
    }
}
Object.assign(globalThis, {Headers, URL, Request, Response});

const types = {
    __proto__: null, html: 'text/html; charset=utf-8', css: 'text/css; charset=utf-8',
    js: 'text/javascript; charset=utf-8', mjs: 'text/javascript; charset=utf-8',
    json: 'application/json', svg: 'image/svg+xml', xml: 'application/xml',
};
const ASSETS = {async fetch(request) {
    if (request.method !== 'GET') return new Response('Method Not Allowed', {status: 405});
    const {pathname} = new URL(request.url);
    const path = pathname === '/' ? '/index.html' : pathname;
    if (!Object.hasOwn(args.assets, path)) return new Response('Not Found', {status: 404});
    const type = types[path.split('.').pop().toLowerCase()] ?? plain;
    return new Response(args.assets[path], {headers: {'content-type': type}});
}};
const {method, path, body, content_type} = args.http;
const request = new Request(path, {method, body, headers: content_type ? {'content-type': content_type} : {}});
globalThis.fetch = async (url, options = {}) => {
    if (method !== 'POST' && (Object.keys(options).some(key => key !== 'method') || (options.method ?? 'GET') !== 'GET')) {
        throw new TypeError('Only HTTPS GET is supported');
    }
    const result = await fetch(String(url), options);
    return new Response(await result.text(), {status: result.status, headers: {'content-type':'application/json'}});
};
const mod = await import('./server.js');
const response = await mod.default.fetch(request, {DB, storage: kv, UNUM, ASSETS, net: capsuleNet, vault: capsuleVault, permissions: capsulePermissions});
if (!(response instanceof Response)) throw new TypeError('Capsule fetch must return a Response');
if (args.form) {
    if (!response.ok || response.headers.get('content-type')?.split(';')[0].trim().toLowerCase() !== 'text/html') {
        throw new Error('GET / and POST / must return successful HTML for native views');
    }
    return response.text();
}
return {
    status: Number(response.status),
    body: String(await response.text()),
    content_type: String(response.headers.get('content-type') ?? plain),
};
