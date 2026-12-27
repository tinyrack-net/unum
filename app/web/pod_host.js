// Trusted host. Never interpolate a Capsule file into this page or the bootstrap document.
(() => {
  'use strict';
  function boot(inspect) {
    addEventListener('message', async function start(event) {
      if (event.source !== parent || event.ports.length !== 1) return;
      removeEventListener('message', start);
      const port = event.ports[0];
      const online = event.data.internet === true;
      if (event.data.capture === true) {
        // Peer connections may bypass normal HTTP interception. This is
        // defense in depth, not a browser-wide guarantee of zero egress.
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCIceTransport'])
          Object.defineProperty(window, name, {value:undefined});
      }
      const pending = new Map();
      let id = 0;
      // The page learns only what the host sends. Hold the latest state until
      // its own scripts have run and could register a listener.
      let refreshing, settle, state, listening = false;
      const announce = () => {
        if (listening && state) dispatchEvent(new CustomEvent('unum:refresh', {detail:state}));
      };
      const refresh = event.data.capture === true ?
        async () => ({state:'idle', finishedAt:null, message:null}) :
        () => refreshing ??= new Promise(resolve => {
          settle = resolve;
          port.postMessage('refresh');
        });
      // Replaceable, so capsules with their own global of this name still run.
      window.unum = Object.freeze({refresh});
      port.onmessage = ({data}) => {
        if (!Array.isArray(data)) {
          if (data.requested) {
            settle?.(data.requested);
            refreshing = settle = undefined;
          } else {
            state = data.refresh;
            announce();
          }
          return;
        }
        const [seq, status, type, text] = data;
        const resolve = pending.get(seq);
        if (!resolve) return;
        pending.delete(seq);
        resolve(new Response([204, 205, 304].includes(status) ? null : text,
          {status, headers:{'Content-Type':type}}));
      };
      // A convenience API only. Validation and authorization happen outside this realm.
      window.fetch = async (path, init = {}) => {
        const external = online && typeof path === 'string' && path.startsWith('https://');
        if (typeof path !== 'string' || (!external && !path.startsWith('/api/')) || pending.size >= 8)
          throw new TypeError('Capsule request not permitted');
        if (external && (Object.keys(init).some(k => k !== 'method') || (init.method ?? 'GET') !== 'GET'))
          throw new TypeError('Only public HTTPS GET is supported');
        const method = String(init.method || 'GET').toUpperCase();
        const type = new Headers(init.headers).get('content-type')?.split(';')[0] ?? null;
        const seq = ++id;
        const packet = JSON.stringify([seq, method, path, init.body ?? null, type]);
        return new Promise(resolve => {
          pending.set(seq, resolve);
          port.postMessage(packet);
        });
      };
      // Only the native capture shell installs an in-frame observer. Its
      // report is untrusted data; it never receives a native binding.
      const report = inspect?.(event.data.actions, () => pending.size);
      const ready = async () => {
        if (event.data.capture !== true) return;
        if (!report) return port.postMessage(null);
        try { port.postMessage({diagnostics:JSON.stringify(await report())}); }
        catch { port.postMessage(null); }
      };
      const nonce = document.head.querySelector('script').nonce;
      const run = (source, target) => {
        const script = document.createElement('script');
        script.nonce = nonce;
        script.textContent = source;
        if (target) target.replaceWith(script);
        else document.body.append(script);
      };
      // innerHTML scripts are inert. Load classic dependencies in document
      // order over the same authenticated bridge, never in the parent realm.
      const template = document.createElement('template');
      template.innerHTML = event.data.html;
      const dependencies = [...template.content.querySelectorAll('script[src],link[rel~=stylesheet][href]')];
      const sources = dependencies.map(node => node.getAttribute(node.localName === 'script' ? 'src' : 'href'));
      for (const node of dependencies) node.removeAttribute('href');
      document.body.replaceChildren(template.content);
      const assets = event.data.assets ?? {};
      if (dependencies.length) {
        try {
          for (const [i,node] of dependencies.entries()) {
            const url = sources[i];
            const remote = url.startsWith('https://');
            if (remote && !online) {
              if (event.data.capture === true) console.warn('Offline: skipped external ' + node.localName);
              continue;
            }
            const path = url.replace(/^(?:\.\/|\/)/, '');
            const js = node.localName === 'script';
            const local = path.split(/[?#]/, 1)[0];
            if (js && node.type === 'module')
              throw new TypeError(`Capsule frontend uses classic scripts, not type=module: ${local}`);
            // Entry files are injected once below, even if explicitly listed.
            if (!remote && local === (js ? 'app.js' : 'app.css')) { node.remove(); continue; }
            if (!remote && (!Object.hasOwn(assets, path) || !path.endsWith(js ? '.js' : '.css')))
              throw new TypeError(`Missing or wrong-type Capsule asset: public/${local}`);
            if (node.hasAttribute('integrity') || (node.localName === 'script' && node.type && !/^(text|application)\/javascript$/i.test(node.type)))
              throw new TypeError('Unsupported Capsule dependency');
            const response = remote ? await window.fetch(url) : new Response(assets[path], {
              headers:{'content-type':js ? 'text/javascript' : 'text/css'}
            });
            const type = response.headers.get('content-type');
            if (!response.ok) throw new TypeError('Capsule dependency unavailable');
            if (node.localName === 'script' && ['text/javascript','application/javascript'].includes(type)) {
              run(await response.text(), node);
            } else if (node.localName === 'link' && type === 'text/css') {
              const sheet = document.createElement('style');
              sheet.textContent = await response.text();
              node.replaceWith(sheet);
            } else throw new TypeError('Unexpected dependency type');
          }
        } catch (error) {
          console.error(error);
          ready();
          document.body.textContent = 'Could not load Capsule dependencies.';
          return;
        }
      }
      const style = document.createElement('style');
      style.textContent = event.data.css;
      document.head.append(style);
      run(event.data.js);
      listening = true;
      announce();
      if (event.data.capture !== true) port.postMessage('loaded');
      ready();
    });
  }

  // hooks: loaded() once the page's scripts ran, refresh() resolving to a
  // status as JSON. Omitted by captures, which never refresh.
  window.unumMountPod = (frame, bundle, invoke, stopped, captureReady, inspect, hooks) => {
    const payload = JSON.parse(bundle);
    const capture = typeof captureReady === 'function';
    payload.capture = capture;
    if (capture) payload.internet = false;
    const online = !capture && payload.internet === true;
    const {port1, port2} = new MessageChannel();
    const nonce = Array.from(crypto.getRandomValues(new Uint8Array(24)), x=>x.toString(16).padStart(2,'0')).join('');
    let active = true, loaded = false, queued = 0, last = 0;
    let start = performance.now(), calls = 0, chain = Promise.resolve();
    let announced = false, refreshing = false;
    function status(text) {
      const {state, finishedAt, message} = JSON.parse(text);
      return {state, finishedAt, message};
    }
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
    // Submit handlers must run during captures too. CSP form-action 'none' blocks navigation.
    frame.sandbox.value = 'allow-scripts allow-forms';
    frame.referrerPolicy = 'no-referrer';
    frame.allow = "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; display-capture 'none'; fullscreen 'none'; payment 'none'; usb 'none'; serial 'none'";
    frame.onload = () => {
      if (loaded || !active || !frame.contentWindow) return stop();
      loaded = true;
      frame.contentWindow.postMessage(payload, '*', [port2]);
    };
    port1.onmessageerror = stop;
    port1.onmessage = ({data}) => {
      if (inspect && active && typeof data?.diagnostics === 'string') {
        if (queued || data.diagnostics.length > 65536) return stop();
        return captureReady(data.diagnostics);
      }
      if (capture && active && data === null) return captureReady();
      if (performance.now() - start > 10000) { calls = 0; start = performance.now(); }
      if (!active || typeof data !== 'string' || data.length > 70000 || ++calls > 60) return stop();
      // Not queued behind page requests: a backend read may take minutes.
      if (data === 'loaded') {
        if (announced) return stop();
        announced = true;
        hooks?.loaded();
        return;
      }
      if (data === 'refresh') {
        if (capture || refreshing) return stop();
        refreshing = true;
        Promise.resolve(hooks ? hooks.refresh() : '{"state":"idle","finishedAt":null,"message":null}').then(text => {
          refreshing = false;
          if (active && frame.isConnected) port1.postMessage({requested:status(text)});
        }).catch(stop);
        return;
      }
      if (++queued > 8) return stop();
      chain = chain.then(async () => {
        if (!active || !frame.isConnected) return stop();
        const packet = JSON.parse(data);
        if (!Array.isArray(packet) || packet.length !== 5) return stop();
        const [seq,method,path,body,type] = packet;
        const external = online && method === 'GET' && typeof path === 'string' && path.startsWith('https://') && body === null && type === null;
        if (seq !== ++last || !['GET','POST'].includes(method) || typeof path !== 'string' ||
            (!external && !path.startsWith('/api/')) || path.length > 2048 || (body !== null && typeof body !== 'string') ||
            ![null,'application/json','text/plain'].includes(type)) return stop();
        const result = JSON.parse(await invoke(data));
        if (active && frame.isConnected) port1.postMessage([seq, ...result]);
        queued--;
      }).catch(stop);
    };
    const csp = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; base-uri 'none'; form-action 'none'; worker-src 'none'; frame-src 'none'`;
    frame.srcdoc = `<!doctype html><html><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><meta http-equiv="Content-Security-Policy" content="${csp}"><script nonce="${nonce}">(${boot.toString()})(${inspect ? inspect.toString() : ''});</script></head><body></body></html>`;
    // The owner's side reports a state change to this view only.
    dispose.refreshed = text => {
      if (active && !capture) port1.postMessage({refresh:status(text)});
    };
    return dispose;
  };
})();
