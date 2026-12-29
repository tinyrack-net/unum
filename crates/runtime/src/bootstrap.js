(async () => {
  const { bindings, inputs, responses, tool_results, args, storage: state } = JSON.parse(snapshot);
  const outputs = Object.create(null), binary = Object.create(null);
  function call(frame) {
    const reply = JSON.parse(hostCall(JSON.stringify(frame)) || 'null');
    if (!reply || reply.error) throw Error(reply?.error || 'Host disconnected');
    return reply;
  }
  function invoke(name, frame) {
    trace.push('tool ' + name);
    if (typeof hostCall !== 'undefined') return call(frame).value;
    if (!Object.hasOwn(tool_results, name) || !tool_results[name].length)
      throw Error('Missing tool fixture: ' + name);
    return tool_results[name].shift();
  }
  let projectDocument;
  const browser = bindings && !bindings.document ? undefined : {
    async document(target = {}) {
      const rows = invoke('browser_snapshot', {tool: {name: 'browser_snapshot', arguments: {...target, document: true}}});
      projectDocument ??= loadProjection();
      return projectDocument(rows);
    },
  };
  const tools = {
    async search(query = {}) { return invoke('tool_search', {search: query}); },
    async call(name, args = {}) { return invoke(name, {tool: {name, arguments: args}}); },
  };
  if (bindings) {
    if (!bindings.search) delete tools.search;
    if (!bindings.call) delete tools.call;
  }
  function decode(data) {
    const values=decodeBytes(data);
    if (!values) throw Error('Invalid base64');
    return new Uint8Array(values);
  }
  // Only the fixed capsule wrappers pass these locals into guest modules.
  let capsuleVault, capsuleNet, capsulePermissions;
  if (typeof podSql === 'function') {
    function decision(group, key) {
      if (typeof hostCall === 'undefined' || typeof key !== 'string') return 'deny';
      const grants = call({permissions:{}}).value[group];
      if (!Object.hasOwn(grants, key)) return 'deny';
      const value = grants[key];
      return value === 'allow' || value === 'ask' ? value : 'deny';
    }
    capsulePermissions = Object.freeze({
      hasCredential: alias => typeof hostCall !== 'undefined' && call({permissions:{}}).value.credentials.includes(alias),
      tool: name => decision('tools', name),
      network: origin => decision('network', origin),
      hasTool: name => decision('tools', name) === 'allow',
      hasNetwork: origin => decision('network', origin) === 'allow',
    });
    // Keep wire descriptors out of JSON, logs and implicit string conversions.
    const parts = new WeakMap();
    function reject() { throw TypeError('Opaque network data can only be sent with socket.write'); }
    function opaque(data) {
      const value = Object.freeze({toJSON: reject, [Symbol.toPrimitive]: reject});
      parts.set(value, data);
      return value;
    }
    function part(data) {
      if (typeof data === 'string') return data;
      if (parts.has(data)) return parts.get(data);
      if (data instanceof Uint8Array) return {binary: encodeBytes(Array.from(data))};
      if (Array.isArray(data)) return data.map(part);
      throw TypeError('Expected text, Uint8Array or network data');
    }
    function compose(first, ...values) {
      if (!Array.isArray(first) || !Object.hasOwn(first, 'raw')) return part(first);
      const data = [first[0]];
      for (let i = 0; i < values.length; i++) data.push(typeof values[i] === 'number' ? String(values[i]) : part(values[i]), first[i+1]);
      return data;
    }
    capsuleVault = Object.freeze({
      get(alias) {
        if (typeof alias !== 'string' || !alias) throw TypeError('Expected a credential alias');
        const field = name => opaque({credential: alias, field: name});
        return Object.freeze({field, username: field('username'), password: field('password'), token: field('token')});
      },
    });
    function request(net) {
      if (typeof hostCall === 'undefined') throw Error('Network sockets require a live capsule');
      return call({net}).value;
    }
    capsuleNet = Object.freeze({
      bytes: (...args) => opaque(compose(...args)),
      base64: (...args) => opaque({base64: compose(...args)}),
      hex: (...args) => opaque({hex: compose(...args)}),
      async connect({hostname, port, tls = true}) {
        const id = request({op: 'connect', hostname, port, tls});
        function read(op, n) {
          const data = request({op, id, n});
          return data === null ? null : decode(data);
        }
        return Object.freeze({
          async read(n) { return read('read', n); },
          async readExactly(n) { return read('readExactly', n); },
          async readLine(n) { return request({op: 'readLine', id, n}); },
          async write(...args) { return request({op: 'write', id, data: compose(...args)}); },
          async startTls() { return request({op: 'startTls', id}); },
          async close() { return request({op: 'close', id}); },
        });
      },
    });
  }
  let log = '';
  const tests = [], trace = [];
  const format = v => typeof v === 'string' ? v : JSON.stringify(v) ?? String(v);
  function record(...values) { log += values.map(format).join(' ') + '\n'; }
  const console = { log: record, warn: record, error: record, debug: record };
  const files = {
    async readText(name) {
      trace.push('read ' + name);
      if (Object.hasOwn(outputs, name)) return outputs[name];
      if (!Object.hasOwn(inputs, name)) throw Error('Missing file grant');
      return inputs[name];
    },
    async writeText(name, value) { trace.push('write ' + name); delete binary[name]; outputs[name] = String(value); },
    async read(name, offset=0, length=65536) {
      trace.push('read bytes ' + name);
      if (Object.hasOwn(binary,name)) return decode(binary[name]).slice(offset,offset+length);
      if (typeof hostCall === 'undefined') {
        if (!Object.hasOwn(inputs,name)) throw Error('Missing mock file');
        return decode(inputs[name]).slice(offset,offset+length);
      }
      return decode(call({read:{name,offset,length}}).body);
    },
    async write(name,bytes){trace.push('write bytes '+name);delete outputs[name];binary[name]=encodeBytes(Array.from(bytes));},
  };
  if (bindings && !bindings.read) {
    delete files.read;
    delete files.readText;
  }
  if (bindings && !bindings.write) {
    delete files.write;
    delete files.writeText;
  }
  const storage = {
    async get(key) { return Object.hasOwn(state, key) ? state[key] : undefined; },
    async set(key, value) { trace.push('set ' + key); Object.defineProperty(state, key, { value, enumerable: true, configurable: true }); },
  };
  const fetch = bindings && !bindings.fetch ? undefined : async function fetch(url, options={}) {
    const method=String(options.method ?? 'GET').toUpperCase();
    const key=method+' '+url;
    trace.push(key);
    let response;
    if (typeof hostCall !== 'undefined') {
      const request = {...options, url, method};
      if (capsuleVault && request.credential != null) {
        const {credential: alias, ...rest} = request;
        if (typeof alias !== 'string' || !alias) throw TypeError('Expected a credential alias');
        response = call({capsule_fetch: {alias, request: rest}});
      } else response = call({fetch: request});
    }
    else if (Object.hasOwn(responses,key)) response=responses[key];
    else if (method==='GET' && Object.hasOwn(responses,url)) response=responses[url];
    else throw Error('Missing '+method+' fixture');
    const {status,body}=response;
    return { status, ok: status >= 200 && status < 300, text: async () => body, json: async () => JSON.parse(body), bytes: async()=>decode(body) };
  };
  const describe = e => String(e) + (e?.stack ? '\n' + e.stack : '');
  let result, error = null;
  try {
    result = await (async () => {
    /*SCRIPT*/
  })();
    const cases = [];
    const test = (name, fn) => cases.push([String(name), fn]);
    const assert = (ok, message = 'Assertion failed') => { if (!ok) throw Error(message); };
    /*TESTS*/
    for (const [name, fn] of cases) {
      try { await fn(); tests.push({ name, error: null }); }
      catch (e) { tests.push({ name, error: describe(e) }); }
    }
  } catch (e) { error = describe(e); }
  return JSON.stringify({ log, error, tests, trace, result: result ?? null, files: outputs, binary_files: binary, storage: state });
})();
