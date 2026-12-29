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
    if (typeof hostCall !== 'undefined') response=call({fetch:{...options,url,method}});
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
