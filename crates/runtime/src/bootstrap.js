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
  const browser = bindings && !bindings.document ? undefined : (() => {
    let projectDocument;
    const tick = browserTick;
    function tool(name, args) {
      return invoke(name, {tool: {name, arguments: args}});
    }
    function snapshotDocument(target) {
      return project(tool('browser_snapshot', {...target, document: true}));
    }
    function project(rows) {
      projectDocument ??= loadProjection();
      return projectDocument(rows);
    }
    function bind({profile, tab = 'main'}) {
      if (typeof profile !== 'string' || !profile || typeof tab !== 'string' || !tab)
        throw TypeError('Expected browser profile and optional tab name');
      return {profile, tab};
    }
    function checkSelector(selector) {
      if (typeof selector !== 'string' || !selector.trim()) throw TypeError('Expected a CSS selector');
    }
    function unique(doc, selector) {
      const matches = doc.querySelectorAll(selector);
      if (matches.length !== 1) throw Error(`Expected exactly one match, got ${matches.length}`);
      return matches[0];
    }
    function checkedRef(ref) {
      if (!Number.isSafeInteger(ref) || ref <= 0) throw TypeError('Expected a positive integer ref');
      return ref;
    }
    function page(target, openingSnapshot, scopeId = null) {
      // Copy only explicit arguments. Neither options nor a borrowed method can retarget a page.
      const send = (name, args) => tool(name, {...args, ...target});
      let elements;
      function subtree() {
        elements = undefined;
        const all = send('browser_snapshot', {document: true, scopes: true});
        const root = all.findIndex(s => scopeId === null ? s.type === 'document' : s.id === scopeId);
        let ancestor = root;
        for (let depth = 0; ancestor !== null; depth++) {
          if (depth >= all.length || !all[ancestor]?.readable) throw Error('Browser scope is stale or unreadable');
          ancestor = all[ancestor].parent;
        }
        // Parent indices are local to each snapshot. Never bind a scope by index or host ref.
        const children = new Map();
        all.forEach(({parent}, i) => {
          if (!children.has(parent)) children.set(parent, []);
          children.get(parent).push(i);
        });
        const included = new Set([root]);
        for (const i of included) {
          if (all[i].readable) for (const child of children.get(i) ?? []) included.add(child);
        }
        const order = [root];
        for (const i of all.keys()) if (i !== root && included.has(i)) order.push(i);
        const indices = new Map(order.map((i, n) => [i, n]));
        return order.map(i => ({...all[i], parent: i === root ? null : indices.get(all[i].parent)}));
      }
      function child(type, selector) {
        checkSelector(selector);
        const scopes = subtree();
        const ref = checkedRef(unique(project(scopes[0].rows), selector).ref);
        const match = scopes.find(s => s.parent === 0 && s.type === type && s.hostRef === ref);
        if (!match?.readable || typeof match.id !== 'string') throw Error(`Missing or unreadable ${type}`);
        return page(target, undefined, match.id);
      }
      function* documents(deep = false) {
        elements = undefined;
        if (typeof deep !== 'boolean') throw TypeError('Expected boolean deep');
        if (!deep && scopeId === null) {
          yield {doc: snapshotDocument(target), id: null};
          return;
        }
        for (const {rows, readable, id} of subtree()) {
          if (readable) yield {doc: project(rows), id};
          if (!deep) break;
        }
      }
      // Record identities before exposing a mutable detached tree, never trust a caller's .ref.
      function remember({doc, id}) {
        elements = new WeakMap();
        for (const node of doc.querySelectorAll('*')) elements.set(node, {ref: node.ref, id});
        return doc;
      }
      function first(selector, {deep} = {}, retain = false) {
        checkSelector(selector);
        for (const entry of documents(deep)) {
          const match = entry.doc.querySelector(selector);
          if (match) {
            if (retain) remember(entry);
            return match;
          }
        }
        return null;
      }
      function resolve(ref) {
        if (typeof ref === 'string') {
          checkSelector(ref);
          return checkedRef(unique(documents().next().value.doc, ref).ref);
        }
        let id = scopeId;
        if (typeof ref === 'object' && ref !== null) {
          if (!elements?.has(ref)) throw TypeError('Expected an Element from the latest document of this scope');
          ({ref, id} = elements.get(ref));
        }
        checkedRef(ref);
        // Revalidate numeric refs and retained Elements, including deep waitFor results.
        if (id !== null) {
          const scope = subtree().find(s => s.id === id);
          if (!scope?.readable || !scope.rows.some(row => row[3] === ref))
            throw Error('Stale ref or ref outside browser scope');
        }
        return ref;
      }
      function action(name, args) {
        elements = undefined;
        return send(name, args);
      }
      const common = {
        async scopes() {
          return subtree().map(({type, hostRef, parent, readable, id}) => ({type, hostRef, parent, readable, id}));
        },
        async frame(selector) { return child('frame', selector); },
        async shadow(selector) { return child('shadow', selector); },
        async document() { return remember(documents().next().value); },
        async text(selector, options) { return first(selector, options)?.textContent.trim() ?? null; },
        async exists(selector, options) { return first(selector, options) !== null; },
        async attribute(selector, name, options) {
          if (typeof name !== 'string' || !name.trim()) throw TypeError('Expected an attribute name');
          return first(selector, options)?.getAttribute(name) ?? null;
        },
        async links(selector = 'a[href]', options = {}) {
          if (selector && typeof selector === 'object' && Object.hasOwn(selector, 'deep')) {
            options = selector;
            selector = 'a[href]';
          }
          checkSelector(selector);
          const links = [];
          for (const {doc} of documents(options.deep)) {
            const roots = new Set(doc.querySelectorAll(selector));
            for (const link of doc.querySelectorAll('a[href]')) {
              for (let node = link; node; node = node.parentElement) {
                if (!roots.has(node)) continue;
                links.push({text: link.textContent.trim(), href: link.getAttribute('href'), ref: link.ref});
                break;
              }
            }
          }
          return links;
        },
        async waitFor(selector, {timeoutMs = 5000, deep} = {}) {
          checkSelector(selector);
          if (!Number.isInteger(timeoutMs) || timeoutMs < 0 || timeoutMs > 10000)
            throw RangeError('Expected timeoutMs from 0 to 10000');
          const deadline = tick(0) + timeoutMs;
          // One immediate read, then back off. Never retry a host error or perform an action.
          for (let attempt = 0; attempt < 13; attempt++) {
            const match = first(selector, {deep}, true);
            if (match) return match;
            const remaining = deadline - tick(0);
            const delay = Math.min(250 * 2 ** attempt, 1000, remaining);
            if (delay <= 0 || tick(delay) >= deadline) break;
          }
          return null;
        },
        async click(ref) { return action('browser_click', {ref: resolve(ref)}); },
        async type(ref, text) { return action('browser_type', {ref: resolve(ref), text}); },
        async select(ref, value) { return action('browser_select', {ref: resolve(ref), value}); },
      };
      if (scopeId !== null) return Object.freeze(common);
      return Object.freeze({
        ...common,
        openingSnapshot,
        async snapshot({format = 'text'} = {}) {
          if (format !== 'text' && format !== 'dom') throw TypeError('Expected text or dom');
          return send('browser_snapshot', {format});
        },
        async close() { return action('browser_close'); },
        async press(key) { return action('browser_press', {key}); },
        async fillSecret({ref, credential, field = 'password'}) {
          if (typeof credential !== 'string' || !credential) throw TypeError('Expected a credential ID or alias');
          return action('browser_fill_secret', {ref: resolve(ref), secret: credential, field});
        },
      });
    }
    return {
      async document(target = {}) { return snapshotDocument(target); },
      page(options) { return page(bind(options)); },
      async open(options) {
        const target = bind(options);
        const openingSnapshot = tool('browser_open', {...target, url: options.url});
        return page(target, openingSnapshot);
      },
    };
  })();
  delete globalThis.browserTick;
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
