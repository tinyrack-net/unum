const origin = 'https://pod.invalid';
const plain = 'text/plain; charset=utf-8';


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
const request = new Request(new URL(path, origin), {method, body, headers: content_type ? {'content-type': content_type} : {}});
globalThis.fetch = (input, options) => fetch(input, options, method !== 'POST');
const mod = await import('./server.js');
const response = await mod.default.fetch(request, {DB, db: DB, storage: kv, UNUM, ASSETS, net: capsuleNet, vault: capsuleVault, permissions: capsulePermissions});
if (!(response instanceof Response)) throw new TypeError('Capsule fetch must return a Response');
if (args.form) {
    if (!response.ok || response.headers.get('content-type')?.split(';')[0].trim().toLowerCase() !== 'text/html') {
        throw new Error('GET / and POST / must return successful HTML for native views');
    }
    return response.text();
}
if (args.bridge_stream && response.body && ![204,205,304].includes(response.status)) {
    const id=++nextSink;
    call({view_body:{id}});
    for await (const bytes of response.body) pushBytes(id,bytes);
    call({finish:{id,cancel:false}});
    return {status:Number(response.status),body:'',content_type:String(response.headers.get('content-type') ?? plain)};
}
return {
    status: Number(response.status),
    body: String(await response.text()),
    content_type: String(response.headers.get('content-type') ?? plain),
};
