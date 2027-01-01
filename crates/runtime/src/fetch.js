// Fetch subset shared by workers and capsule modules. Only descriptors
// cross the worker boundary; alias resolution and signing belong to the host.
function createFetch(now, host) {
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
  // Exclude only time spent waiting for explicit host approval. Use one clock
  // for all signals, including signals reused by more than one request.
  let approvedWait = 0;
  const clock = () => now(0) - approvedWait;
  const networkErrors = new WeakSet();
  // Interpret only live fetch/body envelopes, never fixtures or tool values.
  function call(frame) {
    const reply = host(frame);
    if (reply instanceof Uint8Array) return {done:false, chunk:reply};
    if (Number.isSafeInteger(reply.approval_ms) && reply.approval_ms > 0)
      approvedWait += reply.approval_ms;
    if (!Object.hasOwn(reply, 'fetch_error')) return reply;
    const {code, category, stage, message, outcome} = reply.fetch_error;
    const err = ['FETCH_TIMEOUT','FETCH_READ_IDLE','FETCH_TRANSFER_TIMEOUT','FETCH_BODY_TIMEOUT'].includes(code) ? Object.assign(Error(message), {name: 'TimeoutError'}) : TypeError(message);
    Object.assign(err, {code, category, stage, retryable: false, outcome});
    networkErrors.add(err);
    if (typeof bindFetchError === 'function') bindFetchError(err);
    throw err;
  }
  const abortHandlers = new WeakMap();
  class AbortSignal {
    #deadline;
    #reason;
    #listeners = new Set();
    addEventListener(type, fn) { if (type === 'abort' && fn) this.#listeners.add(fn); }
    removeEventListener(type, fn) { if (type === 'abort') this.#listeners.delete(fn); }
    constructor(deadline = Infinity) { this.#deadline = deadline; }
    static timeout(ms) {
      if (!Number.isSafeInteger(ms) || ms < 0) throw RangeError('Invalid timeout');
      return new AbortSignal(clock() + ms);
    }
    static abort(reason) { const s = new AbortSignal(); s.cancel(reason); return s; }
    cancel(reason = failure('AbortError')) {
      if (this.aborted) return;
      this.#reason = reason;
      abortHandlers.get(this)?.forEach(stop => stop());
      const event = {type:'abort',target:this};
      for (const listener of [...this.#listeners, this.onabort]) {
        try { if (typeof listener === 'function') listener.call(this,event); else listener?.handleEvent(event); } catch {}
      }
      this.#listeners.clear();
    }
    get reason() {
      if (this.#reason === undefined && clock() >= this.#deadline) this.#reason = failure('TimeoutError');
      return this.#reason;
    }
    get aborted() { return this.reason !== undefined; }
    throwIfAborted() { if (this.aborted) throw this.reason; }
    remaining() {
      this.throwIfAborted();
      if (Number.isFinite(this.#deadline)) return Math.max(1, this.#deadline - clock());
    }
  }
  class AbortController {
    signal = new AbortSignal();
    abort(reason) { this.signal.cancel(reason); }
  }

  const sources = new WeakMap(), bodies = new WeakMap(), consumed = new WeakSet();
  function singleChunk(data) {
    return new ReadableStream({pull(controller) {
      const bytes = typeof data === 'string' ? encodeUtf8(data) : data;
      if (bytes.length) controller.enqueue(bytes);
      controller.close();
    }}, {highWaterMark:0});
  }
  class Body {
    constructor(body, headers, inferType = true) {
      this.headers = new Headers(headers);
      if (body instanceof FormData) {
        const form=formBody(body);
        if (!this.headers.has('content-type')) this.headers.set('content-type',form.type);
        body=form.stream;
      } else if (body instanceof Blob) {
        if (body.type && !this.headers.has('content-type')) this.headers.set('content-type',body.type);
        body=body.stream();
      }
      if (body instanceof ArrayBuffer) body = new Uint8Array(body);
      if (ArrayBuffer.isView(body)) body = new Uint8Array(body.buffer, body.byteOffset, body.byteLength).slice();
      else if (body instanceof ReadableStream) {
        if (body.locked || streamDisturbed(body)) throw TypeError('Body already in use');
      } else if (body instanceof URLSearchParams) {
        body = String(body);
        if (!this.headers.has('content-type')) this.headers.set('content-type','application/x-www-form-urlencoded;charset=UTF-8');
      } else if (body != null && !secrets.has(body)) body = String(body);
      sources.set(this, body ?? null);
      if (body != null && !secrets.has(body)) bodies.set(this, body instanceof ReadableStream ? body : singleChunk(body));
      if (inferType && !this.headers.has('content-type')) {
        const expr = secrets.get(body);
        if (expr?.json !== undefined) this.headers.set('content-type', 'application/json');
        else if (expr?.form) this.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
        else if (typeof body === 'string') this.headers.set('content-type', 'text/plain; charset=utf-8');
      }
    }
    get body() { return bodies.get(this) ?? null; }
    get bodyUsed() { return consumed.has(this) || (this.body !== null && streamDisturbed(this.body)); }
    check() { if (this.bodyUsed || this.body?.locked) throw TypeError('Body already in use'); }
    async text() {
      this.check();
      if (secrets.has(sources.get(this))) reject();
      if (!this.body) return '';
      consumed.add(this);
      const decoder = new TextDecoder(), parts = [];
      for await (const chunk of this.body) {
        if (!(chunk instanceof Uint8Array)) throw TypeError('Expected byte stream');
        parts.push(decoder.decode(chunk,{stream:true}));
      }
      parts.push(decoder.decode());
      return parts.join('');
    }
    async json() { return JSON.parse(await this.text()); }
    async bytes() {
      this.check();
      if (secrets.has(sources.get(this))) reject();
      if (!this.body) return new Uint8Array();
      consumed.add(this);
      const parts=[]; let length=0;
      for await (const chunk of this.body) {
        if (!(chunk instanceof Uint8Array)) throw TypeError('Expected byte stream');
        parts.push(chunk); length+=chunk.length;
      }
      const bytes=new Uint8Array(length);let offset=0;
      for (const chunk of parts) { bytes.set(chunk,offset); offset+=chunk.length; }
      return bytes;
    }
    async arrayBuffer() { return (await this.bytes()).buffer; }
    async blob() {return new Blob([await this.bytes()],{type:this.headers.get('content-type') || ''});}
  }
  class Request extends Body {
    constructor(input, init = {}) {
      const source = input instanceof Request ? input : null;
      if ('credential' in init || (source && 'credential' in source))
        throw TypeError('Unsupported Request credential option; use vault.ref or vault.sign');
      if (init.body == null) source?.check();
      super(init.body ?? sources.get(source), init.headers ?? source?.headers);
      this.url = source?.url ?? String(input);
      this.method = String(init.method ?? source?.method ?? 'GET').toUpperCase();
      if (sources.get(this) !== null && ['GET','HEAD'].includes(this.method)) throw TypeError('Unexpected GET/HEAD body');
      this.redirect = init.redirect ?? source?.redirect ?? 'manual';
      if (!['manual','follow','error'].includes(this.redirect)) throw TypeError('Invalid redirect mode');
      this.signal = init.signal ?? source?.signal ?? new AbortSignal();
      if (!(this.signal instanceof AbortSignal)) throw TypeError('Expected AbortSignal');
      this.binary = init.binary ?? source?.binary;
      if (signatures.has(source)) signatures.set(this, signatures.get(source));
    }
    clone() {
      this.check();
      if (!(sources.get(this) instanceof ReadableStream)) return new Request(this);
      const [a,b]=teeResponse(this.body);
      bodies.set(this,a);sources.set(this,a);
      return new Request(this,{body:b});
    }
  }
  function incoming(signal,id) {
    let closed=false, controller;
    const handlers = abortHandlers.get(signal) ?? new Set();
    abortHandlers.set(signal, handlers);
    function close(cancel) {
      if (closed) return;
      closed=true;
      handlers.delete(abort);
      if (cancel) call({body:{id,cancel:true}});
    }
    function abort() { try { close(true); } finally { controller.error(signal.reason); } }
    return new ReadableStream({
      start(c) { controller=c;handlers.add(abort); },
      pull(c) {
        if (closed) return;
        if (signal.aborted) return abort();
        let part;
        try { part=call({body:{id,cancel:false}}); }
        catch (e) { close(false); throw e; }
        if (part.done) { close(false);c.close();return; }
        if (signal.aborted) return abort();
        c.enqueue(part.chunk instanceof Uint8Array ? part.chunk : decode(part.chunk));
      },
      cancel() { close(true); },
    },{highWaterMark:0});
  }
  class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(value='') {return encodeUtf8(String(value).toWellFormed());}
    encodeInto(value,dest) {
      if (!(dest instanceof Uint8Array)) throw TypeError('Expected Uint8Array');
      let read=0,written=0;
      for(const char of String(value)) {
        const data=this.encode(char);
        if (written+data.length>dest.length) break;
        dest.set(data,written); written+=data.length; read+=char.length;
      }
      return {read,written};
    }
  }
  // UTF-8 only. Retain at most the incomplete final scalar, not the response.
  class TextDecoder {
    #pending = new Uint8Array();
    #start = true;
    constructor(label = 'utf-8', options = {}) {
      if (!['utf-8','utf8','unicode-1-1-utf-8'].includes(String(label).trim().toLowerCase())) throw RangeError('Only UTF-8 is supported');
      this.fatal=!!options.fatal; this.ignoreBOM=!!options.ignoreBOM;
    }
    get encoding() { return 'utf-8'; }
    decode(input = new Uint8Array(), options = {}) {
      if (input instanceof ArrayBuffer) input = new Uint8Array(input);
      if (!ArrayBuffer.isView(input)) throw TypeError('Expected bytes');
      const bytes = new Uint8Array(this.#pending.length + input.byteLength);
      bytes.set(this.#pending);
      bytes.set(new Uint8Array(input.buffer, input.byteOffset, input.byteLength), this.#pending.length);
      let end = bytes.length;
      if (options.stream && end) {
        let i = end - 1;
        while (i > 0 && end - i < 4 && (bytes[i] & 192) === 128) i--;
        const lead = bytes[i];
        const width = lead >= 240 && lead <= 244 ? 4 : lead >= 224 && lead < 240 ? 3 : lead >= 194 && lead < 224 ? 2 : 1;
        if (end - i < width) end = i;
      }
      this.#pending = bytes.slice(end);
      let text=decodeUtf8(bytes.subarray(0,end),this.fatal);
      if (text == null) {this.#pending=new Uint8Array();this.#start=true;throw TypeError('Invalid UTF-8');}
      if (!this.ignoreBOM && text.length && this.#start) { text = text.replace(/^\uFEFF/, ''); this.#start = false; }
      if (!options.stream) this.#start = true;
      return text;
    }
  }
  class TextDecoderStream {
    constructor(label,options) {
      const d=new TextDecoder(label,options);
      const t=new TransformStream({transform(bytes,c){const text=d.decode(bytes,{stream:true});if(text)c.enqueue(text);},flush(c){const tail=d.decode();if(tail)c.enqueue(tail);}});
      this.readable=t.readable;this.writable=t.writable;this.encoding=d.encoding;this.fatal=d.fatal;this.ignoreBOM=d.ignoreBOM;
    }
  }
  class TextEncoderStream {
    constructor() {
      const e=new TextEncoder();let tail='';
      const t=new TransformStream({transform(value,c){let text=tail+String(value);tail='';if(/[\uD800-\uDBFF]$/.test(text)){tail=text.slice(-1);text=text.slice(0,-1);}if(text)c.enqueue(e.encode(text));},flush(c){if(tail)c.enqueue(e.encode(tail));}});
      this.readable=t.readable;this.writable=t.writable;this.encoding=e.encoding;
    }
  }
  Object.assign(globalThis,{TextDecoder,TextEncoder,TextDecoderStream,TextEncoderStream});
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
    clone() {
      this.check();
      if (!this.body) return new Response(null,this);
      const [a,b]=teeResponse(this.body);
      bodies.set(this,a);sources.set(this,a);
      return new Response(b,this);
    }
    static json(value, init = {}) {
      const headers = new Headers(init.headers);
      if (!headers.has('content-type')) headers.set('content-type', 'application/json');
      return new Response(JSON.stringify(value), {...init, headers});
    }
  }
  Object.assign(globalThis, {Headers, Request, Response, AbortController, AbortSignal});

  async function fetch(input, options = {}, plainOnly = false) {
    const req = new Request(input, options);
    const {url, method, redirect, signal} = req;
    const body = sources.get(req);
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
    request.stream = true;
    if (secrets.has(body)) request.secret_body = expression(body);
    else if (body instanceof ReadableStream || body instanceof Uint8Array || (typeof body==='string' && body.length>pipeChunk && !sign)) {
      if (sign) throw TypeError('SigV4 requires a buffered text body');
      request.upload=++nextSink;
    } else if (body !== null) request.body = body;
    if (input instanceof Request && options.body == null && body !== null) consumed.add(input);
    const key = method + ' ' + url;
    trace.push(key);
    let reply, hostFailure = false;
    try {
      if (typeof hostCall !== 'undefined') {
        reply = call({fetch: request});
        if (request.upload !== undefined) {
          const id=request.upload;
          if (reply.upload!==id) throw TypeError('Upload destination unavailable');
          let finished=false;
          try {
            for await(const chunk of req.body) {
              signal.throwIfAborted();
              pushBytes(id,chunk);
            }
            signal.throwIfAborted();
            finished=true;
            reply=call({finish:{id,cancel:false}});
          } finally {
            if(!finished) call({finish:{id,cancel:true}});
          }
        }
      } else if (Object.hasOwn(responses, key)) reply = responses[key];
      else if (method === 'GET' && Object.hasOwn(responses, url)) reply = responses[url];
      else throw Error('Missing ' + method + ' fixture');
    } catch (e) {
      hostFailure = networkErrors.has(e);
      throw e;
    } finally {
      if (signal.aborted && typeof hostCall !== 'undefined' && Number.isSafeInteger(reply?.stream)) {
        try { call({body: {id: reply.stream, cancel: true}}); } catch { /* already expired */ }
      }
      if (!hostFailure) signal.throwIfAborted();
    }
    const empty = method === 'HEAD' || [204,205,304].includes(reply.status);
    const init = {
      status: reply.status, headers: reply.headers, statusText: reply.status_text,
      url: reply.url || url, redirected: reply.redirected, type: 'basic',
    };
    if (empty) return new Response(null, init);
    const binary = reply.binary || (typeof hostCall === 'undefined' && req.binary);
    if (Number.isSafeInteger(reply.stream) && typeof hostCall !== 'undefined') {
      return new Response(incoming(signal,reply.stream),init);
    }
    // In-memory test fixtures provide complete data, never live handles.
    return new Response(binary ? decode(reply.body) : reply.body, init);
  }
  return {vault, fetch};
}
