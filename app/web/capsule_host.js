// Trusted host. Never interpolate a Capsule file into this page or the bootstrap document.
(() => {
  'use strict';
  function boot(inspect) {
    // Opaque sandboxing is the security boundary, including for prototype
    // access and child documents. Fail closed if a host drops that boundary.
    if (self === top || self.origin !== 'null') return;
    try { void parent.document; return; } catch {}
    // Also hide storage handles exposed by some WebViews. Run before any
    // markup, dependency, capture observer or guest script in this realm.
    for (const [target, names] of [
      [window, ['localStorage', 'sessionStorage', 'indexedDB', 'webkitIndexedDB', 'caches',
        'cookieStore', 'openDatabase', 'webkitRequestFileSystem', 'webkitResolveLocalFileSystemURL']],
      [navigator, ['storage', 'storageBuckets', 'serviceWorker', 'webkitPersistentStorage', 'webkitTemporaryStorage']],
      [document, ['hasStorageAccess', 'requestStorageAccess', 'requestStorageAccessFor']],
    ]) {
      for (const name of names) Object.defineProperty(target, name, {value:undefined, configurable:false, writable:false});
    }
    Object.defineProperty(document, 'cookie', {get:() => '', set:() => {}, configurable:false});
    addEventListener('message', async function start(event) {
      if (event.source !== parent || event.ports.length !== 1) return;
      removeEventListener('message', start);
      const port = event.ports[0];
      const online = event.data.internet === true;
      const capture = event.data.capture === true;
      if (capture) {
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
      const updates = new EventTarget();
      const on = (name, fn) => {
        if (name !== 'refresh' || typeof fn !== 'function') throw new TypeError('Invalid subscription');
        const notify = e => fn({...e.detail});
        if (listening && state) fn({...state});
        updates.addEventListener(name, notify);
        return () => updates.removeEventListener(name, notify);
      };
      const announce = () => {
        if (!listening || !state) return;
        // Sign-in completion is a one-shot event, never part of a later replay.
        const detail = {...state};
        delete state.signIn;
        updates.dispatchEvent(new CustomEvent('refresh', {detail}));
        dispatchEvent(new CustomEvent('unum:refresh', {detail}));
      };
      const refresh = capture ?
        async () => ({state:'idle', finishedAt:null, message:null}) :
        () => refreshing ??= new Promise(resolve => {
          settle = resolve;
          port.postMessage('refresh');
        });
      const streams = new Map();
      function responseBody(seq, entry) {
        let part = 0, waiting, reading, controller, cancelled = false;
        const finish = () => {
          streams.delete(seq);
          entry.cleanup();
        };
        const send = operation => new Promise((resolve, reject) => {
          waiting = {resolve, reject};
          port.postMessage(JSON.stringify([seq, operation, part++]));
        });
        // A cancel racing a read must wait for that part's terminal flag.
        // Never forward the caller's reason or signal across the channel.
        const cancel = async () => {
          cancelled = true;
          entry.cleanup();
          if (reading) await reading;
          if (streams.has(seq)) await send('cancel');
        };
        const body = new ReadableStream({
          start(c) { controller = c; },
          pull() {
            reading = send('pull');
            return reading;
          },
          cancel,
        }, {highWaterMark:0});
        streams.set(seq, (done, bytes) => {
          const {resolve, reject} = waiting;
          waiting = null;
          if (done !== false) finish();
          if (done === null) return reject(new TypeError('Capsule stream failed'));
          if (!cancelled) {
            if (bytes.length) controller.enqueue(bytes);
            if (done) controller.close();
          }
          resolve();
        });
        entry.abort = reason => {
          controller.error(reason);
          cancel().catch(() => {});
        };
        return body;
      }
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
        if (data.length === 3) {
          const [seq, done, bytes] = data;
          return streams.get(seq)?.(done, bytes);
        }
        const [seq, status, type, text, streamed] = data;
        const entry = pending.get(seq);
        if (!entry) return;
        pending.delete(seq);
        if (!streamed) entry.cleanup();
        try {
          const body = streamed ? responseBody(seq, entry) : [204, 205, 304].includes(status) ? null : text;
          if (entry.aborted) return entry.abort?.();
          entry.resolve(new Response(body, {status, headers:{'Content-Type':type}}));
        } catch (error) {
          entry.abort?.(error);
          entry.reject(error);
        }
      };
      // A convenience API only. Validation and authorization happen outside this realm.
      const request = async (path, init = {}) => {
        const external = online && typeof path === 'string' && (path.startsWith('https://') || path.startsWith('http://'));
        if (typeof path !== 'string' || (!external && !path.startsWith('/api/')) || pending.size >= 8)
          throw new TypeError('Capsule request not permitted');
        if (external && (Object.keys(init).some(k => k !== 'method' && k !== 'signal') || (init.method ?? 'GET') !== 'GET'))
          throw new TypeError('Only HTTP(S) GET is supported');
        if (external) {
          const url = new URL(path);
          if (url.username || url.password) throw new TypeError('URL credentials not permitted');
        }
        const method = String(init.method || 'GET').toUpperCase();
        const type = new Headers(init.headers).get('content-type')?.split(';')[0] ?? null;
        const body = init.body ?? null;
        const seq = id + 1;
        const packet = JSON.stringify([seq, method, path, body, type]);
        if (packet.length > 70000) throw new TypeError('Capsule request too large');
        const signal = init.signal;
        if (signal?.aborted) throw signal.reason;
        return new Promise((resolve, reject) => {
          const abort = () => {
            entry.aborted = true;
            reject(signal.reason);
            entry.abort?.(signal.reason);
          };
          const entry = {resolve, reject, cleanup:() => signal?.removeEventListener('abort', abort)};
          signal?.addEventListener('abort', abort, {once:true});
          id = seq;
          pending.set(seq, entry);
          port.postMessage(packet);
        });
      };
      const failure = code => Object.assign(new Error(code), {code});
      window.fetch = async (path, init) => {
        if (typeof path === 'string' && path.startsWith('/api/__unum/')) throw failure('forbidden');
        return request(path, init);
      };
      const post = async (operation, body) => {
        let response;
        try {
          response = await request('/api/__unum/' + operation, {
            method:'POST', headers:{'Content-Type':'application/json'}, body,
          });
        } catch { throw failure('network'); }
        const reply = await response.json().catch(() => null);
        if (reply?.ok === false && typeof reply.error === 'string' && /^[a-zA-Z0-9_-]{1,64}$/.test(reply.error))
          throw failure(reply.error);
        // Legacy transport errors contain prose, not public error codes. Never retry a write.
        if (response.status === 409) throw failure('conflict');
        if (response.status >= 500) throw failure('network');
        if (!response.ok || reply?.ok !== true) throw failure('invalid_response');
        if (operation === 'sign-in') return {ok:true};
        if (!Object.hasOwn(reply, 'result')) throw failure('invalid_response');
        return reply.result;
      };
      const call = async (tool, args = {}) => {
        if (capture) throw failure('forbidden');
        if (typeof tool !== 'string' || !tool || !args || typeof args !== 'object' || Array.isArray(args))
          throw failure('invalid_arguments');
        let body;
        try { body = JSON.stringify({tool, args}); }
        catch { throw failure('invalid_arguments'); }
        return post('call', body);
      };
      // Activation outlives dispatch. Only accept one request during the actual click.
      // This is a UI guard, not authorization: the parent must independently approve.
      let click;
      addEventListener('click', e => { click = e.isTrusted ? e : null; }, true);
      const signIn = async (...args) => {
        if (capture) throw failure('forbidden');
        if (args.length) throw failure('invalid_arguments');
        if (!click?.eventPhase || !navigator.userActivation?.isActive) throw failure('user_activation_required');
        click = null;
        return post('sign-in', '{}');
      };
      // Replaceable, so capsules with their own global of this name still run.
      window.unum = Object.freeze({refresh, on, call, browser:Object.freeze({signIn})});
      // Only the native capture shell installs an in-frame observer. Its
      // report is untrusted data; it never receives a native binding.
      const report = inspect?.(event.data.actions, () => pending.size + streams.size);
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

  function decodePart(reply, operation) {
    const result = JSON.parse(reply);
    if (!Array.isArray(result) || result.length !== 2) throw new TypeError();
    const [done, chunk] = result;
    if (typeof done !== 'boolean' || typeof chunk !== 'string' || (!done && !chunk) ||
        (operation === 'cancel' && (!done || chunk))) throw new TypeError();
    // atob alone accepts truncated padding and whitespace.
    const binary = atob(chunk);
    if (btoa(binary) !== chunk) throw new TypeError();
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return [done, bytes];
  }

  // hooks: loaded() once the page's scripts ran, refresh() resolving to a
  // status as JSON. Omitted by captures, which never refresh.
  window.unumMountCapsule = (frame, bundle, invoke, stopped, captureReady, inspect, hooks) => {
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
    const streams = new Map();
    function status(text) {
      const {state, finishedAt = null, message = null, error, signIn} = JSON.parse(text);
      const result = {state, finishedAt, message};
      if (state === 'failed' && ['offline','changed','denied','failed'].includes(error)) result.error = error;
      if (state === 'idle' && signIn?.ok === true) result.signIn = {ok:true};
      if (state === 'idle' && signIn?.ok === false && ['cancelled','unavailable','stale'].includes(signIn.error))
        result.signIn = {ok:false, error:signIn.error};
      return result;
    }
    function dispose() {
      active = false;
      streams.clear();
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
        if (queued || streams.size || data.diagnostics.length > 65536) return stop();
        return captureReady(data.diagnostics);
      }
      if (capture && active && data === null) return captureReady();
      if (!active || typeof data !== 'string' || data.length > 70000) return stop();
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
      let packet;
      try { packet = JSON.parse(data); } catch { return stop(); }
      if (!Array.isArray(packet)) return stop();
      // Reserve synchronously, before the shared native invoke queue. A
      // duplicate part must not become valid while waiting behind a pull.
      if (packet.length === 3) {
        const [seq, operation, part] = packet;
        const stream = streams.get(seq);
        if (!stream || stream.busy || part !== stream.next || !['pull','cancel'].includes(operation)) return stop();
        stream.busy = true;
        chain = chain.then(async () => {
          if (!active || !frame.isConnected) return stop();
          const reply = await invoke(JSON.stringify([seq, operation, part]));
          if (!active || !frame.isConnected) return stop();
          let done, bytes;
          try {
            [done, bytes] = decodePart(reply, operation);
          } catch {
            // Malformed/truncated replies are errors, never a successful EOF.
            streams.delete(seq);
            port1.postMessage([seq, null, null]);
            return;
          }
          if (done) streams.delete(seq);
          else { stream.next++; stream.busy = false; }
          port1.postMessage([seq, done, bytes], [bytes.buffer]);
        }).catch(stop);
        return;
      }
      if (performance.now() - start > 10000) { calls = 0; start = performance.now(); }
      if (packet.length !== 5 || ++calls > 60 || ++queued > 8) return stop();
      chain = chain.then(async () => {
        if (!active || !frame.isConnected) return stop();
        const [seq,method,path,body,type] = packet;
        const external = online && method === 'GET' && typeof path === 'string' && (path.startsWith('https://') || path.startsWith('http://')) && body === null && type === null;
        if (seq !== ++last || !['GET','POST'].includes(method) || typeof path !== 'string' ||
            (capture && path.startsWith('/api/__unum/')) ||
            (!external && !path.startsWith('/api/')) || path.length > 2048 || (body !== null && typeof body !== 'string') ||
            ![null,'application/json','text/plain'].includes(type)) return stop();
        if (external) {
          const url = new URL(path);
          if (url.username || url.password) return stop();
        }
        const result = JSON.parse(await invoke(data));
        if (!active || !frame.isConnected) return stop();
        if (!Array.isArray(result) || (result.length !== 3 &&
            !(result.length === 4 && typeof result[3] === 'boolean'))) return stop();
        const [code, mime, text, streamed] = result;
        if (streamed) {
          if (text !== '' || [204, 205, 304].includes(code)) return stop();
          streams.set(seq, {next:0, busy:false});
        }
        port1.postMessage([seq, code, mime, text, streamed]);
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
