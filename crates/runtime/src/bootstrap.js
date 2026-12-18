(async () => {
  const { inputs, responses, args, storage: state, replay: tape = [] } = JSON.parse(snapshot);
  const outputs = Object.create(null), binary = Object.create(null);
  function call(frame) {
    const reply = JSON.parse(hostCall(JSON.stringify(frame)) || 'null');
    if (!reply || reply.error) throw Error(reply?.error || 'Host disconnected');
    return reply;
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
  const storage = {
    async get(key) { return Object.hasOwn(state, key) ? state[key] : undefined; },
    async set(key, value) { trace.push('set ' + key); Object.defineProperty(state, key, { value, enumerable: true, configurable: true }); },
  };
  async function fetch(url, options={}) {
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
  }
  let cursor = 0;
  const pages = new Map();
  const equal = (a,b) => a === b || (a && b && typeof a === 'object' && typeof b === 'object' &&
    Object.keys(a).length === Object.keys(b).length && Object.keys(a).every(k => Object.hasOwn(b,k) && equal(a[k],b[k])));
  async function browserStep(step,tab) {
    trace.push('browser.' + step.op);
    if (typeof hostCall !== 'undefined') return call(tab === 0 ? {browser:step} : {tab:{tab,step}}).value;
    const entry = tape[cursor++];
    if (!entry || (entry.tab??0)!==tab || !equal(entry.step,step)) throw Error('Missing or mismatched browser fixture #' + cursor + ': ' + step.op);
    return entry.value;
  }
  const browser = { pages:()=>Array.from(pages.values()), newPage:url=>browser.open(url), async open(url) {
    const id = [0,1,2,3].find(i=>!pages.has(i));
    if (id===undefined) throw Error('At most four tabs');
    pages.set(id,null);
    try { await browserStep({op:'open',url},id); } catch(e){pages.delete(id);throw e;}
    const send = (op,data={}) => {
      if (pages.get(id) !== page) throw Error('Closed page');
      return browserStep({op,...data},id);
    };
    const page = {
      login:()=>send('login'),
      submit:(url,fields)=>send('submit',{url,fields}),
      upload:(url,name,field='file')=>send('upload',{url,name,field}),
      download:(url,name)=>send('download',{url,name}),
      getByText:text=>page.locator('agent:'+JSON.stringify({text})),
      getByRole:(role,{name}={})=>page.locator('agent:'+JSON.stringify({role,name})),
      requestHelp:({reason,resume})=>send('help',{reason,resume}),
      goto:url=>send('goto',{url}), reload:()=>send('reload'), back:()=>send('back'),
      snapshot:()=>send('snapshot'), screenshot:async()=>decode(await send('screenshot')),
      exists:selector=>send('exists',{selector}), text:selector=>send('read',{selector,attribute:null}),
      attribute:(selector,attribute)=>send('read',{selector,attribute}),
      extractAll:(selector,fields)=>send('extract',{selector,fields:Object.fromEntries(Object.entries(fields).map(([k,v])=>[k,{selector:v.selector,attribute:v.attribute??null,text:v.text??false}]))}),
      waitForSelector:selector=>send('wait',{selector}), waitForURL:url=>send('wait_url',{url}),
      click:selector=>send('click',{selector}), press:key=>send('press',{key}),
      fill:(selector,text)=>send('fill',{selector,text}),select:(selector,text)=>send('select',{selector,text}),
      scroll:(down=true)=>send('scroll',{down}),
      async close(){await send('close');pages.delete(id);},
      locator:selector=>({text:()=>page.text(selector),attribute:key=>page.attribute(selector,key),exists:()=>page.exists(selector),click:()=>page.click(selector),fill:text=>page.fill(selector,text),wait:()=>page.waitForSelector(selector)}),
    };
    pages.set(id,page);
    return page;
  }};
  const describe = e => String(e) + (e?.stack ? '\n' + e.stack : '');
  let result, error = null;
  try {
    result = await (async () => {
    /*SCRIPT*/
  })();
    if (typeof hostCall === 'undefined' && cursor !== tape.length) throw Error('Unused browser fixtures');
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
