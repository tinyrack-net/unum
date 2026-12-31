// Buffered Fetch subset shared by workers and capsule modules. Only descriptors
// cross the worker boundary; alias resolution and signing belong to the host.
function createFetch(now) {
  const secrets = new WeakMap(), signatures = new WeakMap();
  function reject() { throw TypeError('Opaque Vault expression; use fetch'); }
  function opaque(expr) {
    const value = Object.freeze({toJSON: reject, [Symbol.toPrimitive]: reject});
    secrets.set(value, expr);
    return value;
  }
  function expression(value) {
    if (secrets.has(value)) return secrets.get(value);
    if (typeof value === 'string') return value;
    throw TypeError('Expected text or Vault expression');
  }
  function compose(parts, ...values) {
    if (!Array.isArray(parts) || !Object.hasOwn(parts, 'raw')) throw TypeError('Expected tagged template');
    const concat = [expression(parts[0])];
    values.forEach((v, i) => concat.push(typeof v === 'number' ? String(v) : expression(v), expression(parts[i+1])));
    return opaque({concat});
  }
  function transform(name) {
    return (input, ...values) => opaque({[name]: expression(Array.isArray(input) ? compose(input, ...values) : input)});
  }
  function fields(obj, convert) {
    if (!obj || typeof obj !== 'object' || Array.isArray(obj) || secrets.has(obj)) throw TypeError('Expected object');
    return Object.fromEntries(Object.entries(obj).map(([k,v]) => [k, convert(v)]));
  }
  function tree(value) {
    if (secrets.has(value)) return expression(value);
    if (Array.isArray(value)) return value.map(tree);
    if (value === null || typeof value !== 'object') return value;
    // Literal keys such as ref/field must never become expressions.
    return {object: fields(value, tree)};
  }
  function alias(value) {
    if (typeof value !== 'string' || !value.trim()) throw TypeError('Expected a credential alias');
    return value;
  }
  const vault = Object.freeze({
    ref(name, field = 'token') {
      if (typeof field !== 'string' || !field) throw TypeError('Expected a credential field');
      return opaque({ref: alias(name), field});
    },
    compose, base64: transform('base64'), base64url: transform('base64url'),
    encodeURIComponent: transform('encodeURIComponent'),
    json: value => opaque({json: tree(value)}),
    form: obj => opaque({form: fields(obj, expression)}),
    sign(input, {type, credential}) {
      if (type !== 'aws-sigv4') throw TypeError('Unsupported signature type');
      const request = new Request(input);
      signatures.set(request, alias(credential));
      return request;
    },
  });

  function headerName(key) {
    key = String(key).toLowerCase();
    if (!/^[!#$%&'*+.^_`|~0-9a-z-]+$/.test(key)) throw TypeError('Invalid header name');
    return key;
  }
  class Headers extends Map {
    constructor(init = {}) {
      super();
      for (const pair of init[Symbol.iterator] ? init : Object.entries(init)) {
        if (!Array.isArray(pair) || pair.length !== 2) throw TypeError('Expected header pair');
        this.append(...pair);
      }
    }
    get(key) { return super.get(headerName(key)) ?? null; }
    has(key) { return super.has(headerName(key)); }
    delete(key) { super.delete(headerName(key)); }
    set(key, value) {
      if (!secrets.has(value)) {
        value = String(value).trim();
        if (/[\r\n\0]/.test(value)) throw TypeError('Invalid header value');
      }
      super.set(headerName(key), value);
    }
    append(key, value) {
      const old = this.get(key);
      if (old !== null) {
        if (!secrets.has(value)) value = String(value).trim();
        value = secrets.has(old) || secrets.has(value) ? compose`${old}, ${value}` : old + ', ' + value;
      }
      this.set(key, value);
    }
  }

  // QuickJS has no event loop. Check lazily and send the remaining host timeout.
  function failure(name) { return Object.assign(Error(name), {name}); }
  class AbortSignal {
    #deadline;
    #reason;
    constructor(deadline = Infinity) { this.#deadline = deadline; }
    static timeout(ms) {
      if (!Number.isSafeInteger(ms) || ms < 0) throw RangeError('Invalid timeout');
      return new AbortSignal(now(0) + ms);
    }
    static abort(reason) { const s = new AbortSignal(); s.cancel(reason); return s; }
    cancel(reason = failure('AbortError')) { if (!this.aborted) this.#reason = reason; }
    get reason() {
      if (this.#reason === undefined && now(0) >= this.#deadline) this.#reason = failure('TimeoutError');
      return this.#reason;
    }
    get aborted() { return this.reason !== undefined; }
    throwIfAborted() { if (this.aborted) throw this.reason; }
    remaining() {
      this.throwIfAborted();
      if (Number.isFinite(this.#deadline)) return Math.max(1, this.#deadline - now(0));
    }
  }
  class AbortController {
    signal = new AbortSignal();
    abort(reason) { this.signal.cancel(reason); }
  }

  class Body {
    bodyUsed = false;
    constructor(body, headers, inferType = true) {
      this.headers = new Headers(headers);
      if (body instanceof ArrayBuffer) body = new Uint8Array(body);
      if (ArrayBuffer.isView(body)) body = new Uint8Array(body.buffer, body.byteOffset, body.byteLength).slice();
      else if (body != null && !secrets.has(body)) body = String(body);
      this.body = body ?? null;
      if (inferType && !this.headers.has('content-type')) {
        const expr = secrets.get(body);
        if (expr?.json !== undefined) this.headers.set('content-type', 'application/json');
        else if (expr?.form) this.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
        else if (typeof body === 'string') this.headers.set('content-type', 'text/plain; charset=utf-8');
      }
    }
    check() { if (this.bodyUsed) throw TypeError('Body already consumed'); }
    consume() {
      this.check();
      if (secrets.has(this.body)) reject();
      this.bodyUsed = this.body !== null;
      return this.body ?? '';
    }
    async text() {
      const body = this.consume();
      return (typeof body === 'string' ? body : decodeUtf8(Array.from(body))).replace(/^\uFEFF/, '');
    }
    async json() { return JSON.parse(await this.text()); }
    async bytes() {
      const body = this.consume();
      return typeof body === 'string' ? new Uint8Array(encodeUtf8(body)) : body.slice();
    }
    async arrayBuffer() { return (await this.bytes()).buffer; }
  }
  class Request extends Body {
    constructor(input, init = {}) {
      const source = input instanceof Request ? input : null;
      if ('credential' in init || (source && 'credential' in source))
        throw TypeError('Unsupported Request credential option; use vault.ref or vault.sign');
      if (init.body == null) source?.check();
      super(init.body ?? source?.body, init.headers ?? source?.headers);
      this.url = source?.url ?? String(input);
      this.method = String(init.method ?? source?.method ?? 'GET').toUpperCase();
      if (this.body !== null && ['GET','HEAD'].includes(this.method)) throw TypeError('Unexpected GET/HEAD body');
      this.redirect = init.redirect ?? source?.redirect ?? 'manual';
      if (!['manual','follow','error'].includes(this.redirect)) throw TypeError('Invalid redirect mode');
      this.signal = init.signal ?? source?.signal ?? new AbortSignal();
      if (!(this.signal instanceof AbortSignal)) throw TypeError('Expected AbortSignal');
      this.binary = init.binary ?? source?.binary;
      if (signatures.has(source)) signatures.set(this, signatures.get(source));
    }
    clone() { return new Request(this); }
  }
  class Response extends Body {
    constructor(body = null, init = {}) {
      super(body, init.headers, init.type !== 'basic');
      this.status = Number(init.status ?? 200);
      this.statusText = String(init.statusText ?? '');
      this.url = init.url ?? '';
      this.redirected = !!init.redirected;
      this.type = init.type ?? 'default';
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    clone() { this.check(); return new Response(this.body, this); }
    static json(value, init = {}) {
      const headers = new Headers(init.headers);
      if (!headers.has('content-type')) headers.set('content-type', 'application/json');
      return new Response(JSON.stringify(value), {...init, headers});
    }
  }
  Object.assign(globalThis, {Headers, Request, Response, AbortController, AbortSignal});

  async function fetch(input, options = {}, plainOnly = false) {
    const req = new Request(input, options);
    const {url, method, body, redirect, signal} = req;
    const sign = signatures.get(req);
    if (plainOnly && (method !== 'GET' || req.headers.size || sign))
      throw TypeError('Only a plain GET is supported outside POST handlers');
    const headers = Object.create(null), secret_headers = Object.create(null);
    for (const [key, value] of req.headers) {
      if (secrets.has(value)) secret_headers[key] = expression(value);
      else headers[key] = value;
    }
    const request = {url, method, headers, secret_headers, redirect, sign,
      binary: req.binary ?? true, timeout_ms: signal.remaining()};
    if (secrets.has(body)) request.secret_body = expression(body);
    else if (body instanceof Uint8Array) {
      // The existing request wire only accepts UTF-8. Never silently replace bytes.
      request.body = decodeUtf8(Array.from(body));
      const encoded = encodeUtf8(request.body);
      if (encoded.length !== body.length || !body.every((b,i) => b === encoded[i])) throw TypeError('Expected UTF-8 request body');
    } else if (body !== null) request.body = body;
    if (input instanceof Request && options.body == null && body !== null) input.bodyUsed = true;
    const key = method + ' ' + url;
    trace.push(key);
    let reply;
    try {
      if (typeof hostCall !== 'undefined') {
        reply = call({fetch: request});
      } else if (Object.hasOwn(responses, key)) reply = responses[key];
      else if (method === 'GET' && Object.hasOwn(responses, url)) reply = responses[url];
      else throw Error('Missing ' + method + ' fixture');
    } finally { signal.throwIfAborted(); }
    const empty = method === 'HEAD' || [204,205,304].includes(reply.status);
    const binary = reply.binary || (typeof hostCall === 'undefined' && req.binary);
    return new Response(empty ? null : binary ? decode(reply.body) : reply.body, {
      status: reply.status, headers: reply.headers, statusText: reply.status_text,
      url: reply.url || url, redirected: reply.redirected, type: 'basic',
    });
  }
  return {vault, fetch};
}
