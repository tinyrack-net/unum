// Trusted host. Never interpolate a Pod file into this page or the bootstrap document.
(() => {
  'use strict';
  function boot() {
    addEventListener('message', function start(event) {
      if (event.source !== parent || event.ports.length !== 1) return;
      removeEventListener('message', start);
      const port = event.ports[0];
      const pending = new Map();
      let id = 0;
      port.onmessage = ({data}) => {
        const [seq, status, type, text] = data;
        const resolve = pending.get(seq);
        if (!resolve) return;
        pending.delete(seq);
        resolve(new Response([204, 205, 304].includes(status) ? null : text,
          {status, headers:{'Content-Type':type}}));
      };
      // A convenience API only. Validation and authorization happen outside this realm.
      window.fetch = async (path, init = {}) => {
        if (typeof path !== 'string' || !path.startsWith('/api/') || pending.size >= 8)
          throw new TypeError('Expected a local Pod API path');
        const method = String(init.method || 'GET').toUpperCase();
        const type = new Headers(init.headers).get('content-type')?.split(';')[0] ?? null;
        const seq = ++id;
        const packet = JSON.stringify([seq, method, path, init.body ?? null, type]);
        return new Promise(resolve => {
          pending.set(seq, resolve);
          port.postMessage(packet);
        });
      };
      const style = document.createElement('style');
      style.textContent = event.data.css;
      document.head.append(style);
      const script = document.createElement('script');
      script.nonce = document.head.querySelector('script').nonce;
      script.textContent = event.data.js;
      document.body.innerHTML = event.data.html;
      document.body.append(script);
    });
  }

  window.unumMountPod = (frame, bundle, invoke, stopped) => {
    const {port1, port2} = new MessageChannel();
    const nonce = Array.from(crypto.getRandomValues(new Uint8Array(24)), x=>x.toString(16).padStart(2,'0')).join('');
    let active = true, loaded = false, queued = 0, last = 0;
    let start = performance.now(), calls = 0, chain = Promise.resolve();
    function dispose() {
      active = false;
      frame.onload = null;
      port1.close();
      port2.close();
      frame.removeAttribute('srcdoc');
    }
    function stop() {
      if (!active) return;
      dispose();
      stopped();
    }
    frame.sandbox.value = 'allow-scripts allow-forms';
    frame.referrerPolicy = 'no-referrer';
    frame.allow = "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; display-capture 'none'; fullscreen 'none'; payment 'none'; usb 'none'; serial 'none'";
    frame.onload = () => {
      if (loaded || !active || !frame.contentWindow) return stop();
      loaded = true;
      frame.contentWindow.postMessage(JSON.parse(bundle), '*', [port2]);
    };
    port1.onmessageerror = stop;
    port1.onmessage = ({data}) => {
      if (performance.now() - start > 10000) { calls = 0; start = performance.now(); }
      if (!active || typeof data !== 'string' || data.length > 70000 || ++queued > 8 || ++calls > 60) return stop();
      chain = chain.then(async () => {
        if (!active || !frame.isConnected) return stop();
        const packet = JSON.parse(data);
        if (!Array.isArray(packet) || packet.length !== 5) return stop();
        const [seq,method,path,body,type] = packet;
        if (seq !== ++last || !['GET','POST'].includes(method) || typeof path !== 'string' ||
            !path.startsWith('/api/') || path.length > 2048 || (body !== null && typeof body !== 'string') ||
            ![null,'application/json','text/plain'].includes(type)) return stop();
        const result = JSON.parse(await invoke(data));
        if (active && frame.isConnected) port1.postMessage([seq, ...result]);
        queued--;
      }).catch(stop);
    };
    const csp = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; base-uri 'none'; form-action 'none'; worker-src 'none'; frame-src 'none'`;
    frame.srcdoc = `<!doctype html><html><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><meta http-equiv="Content-Security-Policy" content="${csp}"><script nonce="${nonce}">(${boot.toString()})();</script></head><body></body></html>`;
    return dispose;
  };
})();
