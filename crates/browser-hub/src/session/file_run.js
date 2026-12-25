// Trusted CDP function, called on a new offline data: target after the owner
// consented to running this file. Same policy as interactiveFileShell in
// app/lib/src/pages/capture_renderer.dart; no message listener or host binding.
function (source) {
  'use strict';
  const policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; worker-src 'none'; form-action 'none'; base-uri 'none'; object-src 'none'";
  const meta = document.createElement('meta');
  meta.httpEquiv = 'Content-Security-Policy';
  meta.content = policy + '; frame-src about:';
  document.head.append(meta);
  const frame = document.createElement('iframe');
  frame.setAttribute('sandbox', 'allow-scripts');
  // A real user's click activates the frame; let synthetic input focus fields too.
  frame.allow = "focus-without-user-activation *; camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; display-capture 'none'; fullscreen 'none'; payment 'none'; usb 'none'; serial 'none'";
  frame.referrerPolicy = 'no-referrer';
  frame.style.cssText = 'display:block;border:0;width:100vw;height:100vh';
  document.body.style.margin = '0';
  // No newline before the file, so error positions match its own lines.
  frame.srcdoc = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}; frame-src 'none'"><meta name="referrer" content="no-referrer"><meta http-equiv="x-dns-prefetch-control" content="off">${source}`;
  return new Promise(resolve => {
    frame.onload = () => resolve(0);
    document.body.append(frame);
  });
}
