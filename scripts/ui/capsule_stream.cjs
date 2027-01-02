// node scripts/ui/capsule_stream.cjs (Playwright, or PROBE_PLAYWRIGHT pointing at playwright-core)
const assert = require('node:assert/strict');
const path = require('node:path');
const {chromium} = require(process.env.PROBE_PLAYWRIGHT || 'playwright');

async function mount(page, internet = false, capture = false) {
  await page.evaluate(({internet, capture}) => {
    window.dispose?.();
    const frame = document.createElement('iframe');
    document.body.replaceChildren(frame);
    window.calls = [];
    window.stops = window.busy = window.overlap = 0;
    window.loaded = false;
    window.release = null;
    const bundle = {html:'', css:'', js:'window.ready = true', internet};
    const routes = new Map();
    window.dispose = unumMountCapsule(frame, JSON.stringify(bundle), async data => {
      if (busy++) overlap++;
      const packet = JSON.parse(data);
      calls.push(packet);
      const [seq, op, part] = packet;
      try {
        if (packet.length === 5) {
          routes.set(seq, part);
          if (part === '/api/legacy') return '[200,"text/plain","ok"]';
          if (part === '/api/slow') await new Promise(r => window.release = r);
          return '[201,"application/octet-stream","",true]';
        }
        if (op === 'cancel') return '[true,""]';
        switch (routes.get(seq)) {
          case '/api/wait': await new Promise(r => window.release = r); break;
          case '/api/bad': if (part) return '[false,"AA"]'; break;
          case '/api/error': if (part) return '[false,""]'; break;
          case '/api/cut': if (part) return '[true,'; break;
          case '/api/revoked': throw Error('revoked');
          case '/api/long': return JSON.stringify([part === 99, btoa(String.fromCharCode(part))]);
        }
        return part ? '[true,"mIA="]' : '[false,"8J8="]';
      } finally { busy--; }
    }, () => stops++, capture ? () => window.loaded = true : undefined,
    undefined, {loaded:() => window.loaded = true});
  }, {internet, capture});
  await page.waitForFunction(() => loaded);
  const frame = page.frames().find(f => f.url() === 'about:srcdoc');
  assert.equal(await frame.evaluate(() => self.origin), 'null');
  assert.equal(await frame.evaluate(() => {
    document.cookie = 'probe=temporary';
    return document.cookie === '' && [localStorage, sessionStorage, indexedDB, caches, window.cookieStore,
      window.openDatabase, navigator.storage, navigator.storageBuckets, navigator.serviceWorker,
      document.requestStorageAccess].every(value => value === undefined);
  }), true, 'no durable browser APIs in live or capture frames');
  return frame;
}

async function test(page) {
  await page.addScriptTag({path:path.resolve(__dirname, '../../app/web/capsule_host.js')});
  let frame = await mount(page);
  assert.deepEqual(await frame.evaluate(async () => {
    window.response = await fetch('/api/long');
    const legacy = await fetch('/api/legacy');
    return [response instanceof Response, response.body instanceof ReadableStream,
      response.status, response.headers.get('content-type'), await legacy.text()];
  }), [true, true, 201, 'application/octet-stream', 'ok']);
  assert.equal(await page.evaluate(() => calls.length), 2); // no speculative pull
  assert.deepEqual(await frame.evaluate(async () => [...new Uint8Array(await response.arrayBuffer())]),
    Array.from({length:100}, (_, i) => i));
  assert.deepEqual(await page.evaluate(() => calls.slice(2)), Array.from({length:100}, (_, i) => [1,'pull',i]));
  assert.deepEqual(await frame.evaluate(async () => Promise.all(Array.from({length:8}, async () =>
    (await fetch('/api/utf8')).text()))), Array(8).fill(String.fromCodePoint(0x1f600)));
  for (const route of ['bad','error','cut']) {
    assert.equal(await frame.evaluate(async route => {
      const reader = (await fetch('/api/' + route)).body.getReader();
      await reader.read();
      return reader.read().then(() => 'unexpected EOF', e => e.name);
    }, route), 'TypeError');
  }
  assert.equal(await page.evaluate(() => stops + overlap), 0);

  // Frame-local variables and pending stream handles must not cross a remount.
  await frame.evaluate(() => { window.scratch = 'temporary'; });
  frame = await mount(page, true);
  assert.deepEqual(await frame.evaluate(() => [typeof window.scratch, typeof window.response]),
    ['undefined', 'undefined']);
  await frame.evaluate(async () => {
    for (const init of [{headers:{x:'x'}}, {credentials:'include'}, {method:'POST'}, {signal:AbortSignal.abort()}]) {
      await fetch('https://example.invalid/', init).then(() => { throw Error('permitted'); }, () => {});
    }
    await fetch('https://user@example.invalid/').then(() => { throw Error('permitted'); }, () => {});
    const response = await fetch('https://example.invalid/');
    await response.body.cancel('not forwarded');
    window.ac = new AbortController();
    const reader = (await fetch('/api/wait', {signal:ac.signal})).body.getReader();
    window.readResult = reader.read().catch(e => e.name);
  });
  await page.waitForFunction(() => release);
  assert.equal(await frame.evaluate(() => {
    ac.abort();
    window.legacy = fetch('/api/legacy').then(r => r.text());
    return readResult;
  }), 'AbortError');
  await page.evaluate(() => release());
  await page.waitForFunction(() => calls.some(p => p[0] === 2 && p[1] === 'cancel'));
  assert.equal(await frame.evaluate(() => legacy), 'ok');
  assert.deepEqual(await page.evaluate(() => calls.filter(p => p[0] <= 2)), [
    [1,'GET','https://example.invalid/',null,null], [1,'cancel',0],
    [2,'GET','/api/wait',null,null], [2,'pull',0], [2,'cancel',1],
  ]);
  assert.equal(await page.evaluate(() => stops + overlap), 0);

  frame = await mount(page);
  await frame.evaluate(() => {
    window.ac = new AbortController();
    window.result = fetch('/api/slow', {signal:ac.signal}).catch(e => e.name);
    ac.abort();
  });
  await page.waitForFunction(() => release);
  assert.equal(await frame.evaluate(() => result), 'AbortError');
  await page.evaluate(() => release());
  await page.waitForFunction(() => calls.length === 2);
  assert.deepEqual(await page.evaluate(() => calls[1]), [1,'cancel',0]);
  frame = await mount(page, true, true);
  assert.deepEqual(await frame.evaluate(async () => [
    await fetch('https://example.invalid/').catch(e => e.name), await (await fetch('/api/legacy')).text(),
  ]), ['TypeError','ok']);

  // Exercise the trusted boundary independently of convenience API checks.
  for (const scenario of ['unknown','part','busy','revoked','rate','queue']) {
    frame = await mount(page);
    await frame.evaluate(async scenario => {
      const post = MessagePort.prototype.postMessage;
      let channel;
      MessagePort.prototype.postMessage = function(...args) {
        channel = this;
        return post.apply(this,args);
      };
      const route = {busy:'wait',revoked:'revoked',queue:'slow'}[scenario] || 'stream';
      const response = fetch('/api/' + route);
      const send = packet => channel.postMessage(JSON.stringify(packet));
      if (scenario === 'queue' || scenario === 'rate') {
        if (scenario === 'rate') await response;
        for (let i = 2; i <= (scenario === 'queue' ? 9 : 61); i++) {
          if (scenario === 'rate' && i !== 61) await fetch('/api/legacy');
          else send([i,'GET','/api/legacy',null,null]);
        }
        return;
      }
      await response;
      send([scenario === 'unknown' ? 2 : 1,'pull',scenario === 'part' ? 1 : 0]);
      if (scenario === 'busy') send([1,'pull',1]);
    }, scenario);
    await page.waitForFunction(() => stops === 1);
    assert.equal(await page.evaluate(() => calls.length), {busy:2,revoked:2,rate:60}[scenario] || 1, scenario);
  }
}

(async () => {
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({offline:true, serviceWorkers:'block'});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    page.on('request', request => errors.push(request.resourceType()));
    page.setDefaultTimeout(5000);
    await test(page);
    assert.deepEqual(errors, []);
    console.log('PASS isolated Chromium', browser.version(), 'capsule stream bridge');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
