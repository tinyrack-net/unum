// Executed once in the trusted blank target. Only CDP holds this closure's
// object handle. unumMountCapsule serializes calls, so one queue slot suffices.
function (bundle) {
  'use strict';
  const meta = document.createElement('meta');
  meta.httpEquiv = 'Content-Security-Policy';
  meta.content = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-src about:; img-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'; connect-src 'none'";
  document.head.append(meta);
  document.documentElement.style.colorScheme = 'light dark';
  document.body.style.margin = '0';
  const frame = document.createElement('iframe');
  frame.style.cssText = 'display:block;border:0;width:100vw;height:100vh';
  let pending, stopped = false, ready = false, changed = performance.now();
  const send = packet => new Promise(resolve => { pending = {packet, resolve}; });
  unumMountCapsule(frame, bundle, send, () => { stopped = true; }, () => {
    ready = true;
    changed = performance.now();
  });
  document.body.append(frame);
  return function poll(reply, acted) {
    if (acted) changed = performance.now();
    if (stopped || !frame.isConnected) throw new Error('Capsule bridge stopped');
    if (reply !== null) {
      pending.resolve(reply);
      pending = null;
      changed = performance.now();
      return null;
    }
    if (pending) return pending.packet;
    return ready && performance.now() - changed >= 300;
  };
}
