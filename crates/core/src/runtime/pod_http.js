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
globalThis.URL = URL;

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
const request = new Request(new URL(path), {method, body, headers: content_type ? {'content-type': content_type} : {}});
globalThis.fetch = (input, options) => fetch(input, options, method !== 'POST');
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
