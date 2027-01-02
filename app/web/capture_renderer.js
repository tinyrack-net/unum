// Trusted shell. The observer is serialized into the opaque frame, not called
// here. Unlike CDP isolated-world observations its diagnostics are advisory.
(() => {
  'use strict';
  function inspect(actions, pending) {
    const act = (/*ACTION*/null);
    const layout = () => (/*LAYOUT*/null);
    const errors = [], warnings = [], steps = [];
    function record(list, value) {
      if (list.length < 10) list.push(String(value).slice(0, 400));
    }
    addEventListener('error', e => record(errors, e.message || 'script error'));
    addEventListener('unhandledrejection', e => record(errors, e.reason));
    console.error = value => record(errors, value);
    console.warn = value => record(warnings, value);
    const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
    async function settle() {
      do {
        while (pending()) await delay(30);
        await delay(300);
      } while (pending());
    }
    return async () => {
      await settle();
      for (const action of actions) {
        const step = steps.length + 1, deadline = performance.now() + 800;
        let result = act(action);
        while (result.wait && performance.now() < deadline) {
          await delay(40);
          result = act(action);
        }
        if (!result.ok) {
          steps.push({step, error:result.wait || result.error || 'interaction failed'});
          break;
        }
        steps.push({step, ok:true});
        await settle();
      }
      const info = {...layout(), errors, warnings};
      if (actions.length) {
        info.actions = steps;
        info.actionsOk = steps.length === actions.length && steps.every(s => s.ok);
      }
      return info;
    };
  }

  const decode = s => new TextDecoder().decode(Uint8Array.from(atob(s), c => c.charCodeAt(0)));
  const channel = window.UnumCapsule || window.chrome?.webview || window.webkit?.messageHandlers?.UnumCapsule;
  let pending;
  window.unumCapsuleReply = data => {
    const resolve = pending;
    pending = null;
    if (resolve) resolve(decode(data));
  };
  window.chrome?.webview?.addEventListener('message', e => window.unumCapsuleReply(e.data));
  const send = data => new Promise(resolve => { pending = resolve; channel.postMessage(data); });
  const stop = () => channel.postMessage('stopped');
  const frame = document.createElement('iframe');
  const done = info => info ? channel.postMessage('done:' + info) : stop();
  window.unumMountCapsule(frame, decode(document.currentScript.dataset.bundle), send, stop, done, inspect);
  document.body.append(frame);
})();
