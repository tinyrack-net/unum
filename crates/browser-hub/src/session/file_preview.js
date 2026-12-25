// Trusted CDP function, called on a new offline data: target. The file is
// only a value. Never install the original markup in a live document.
function (source, expand) {
  'use strict';
  const policy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; form-action 'none'; base-uri 'none'; object-src 'none'";
  const meta = document.createElement('meta');
  meta.httpEquiv = 'Content-Security-Policy';
  meta.content = policy + '; frame-src about:';
  document.head.append(meta);

  // Template contents have no browsing context or resource loader. Rebuild
  // static markup like app/lib/src/files/static_html.dart, without URLs,
  // handlers, forms, nested documents, animations with targets or raw HTML.
  const template = document.createElement('template');
  const html = template.content.ownerDocument.createElement('html');
  html.innerHTML = source;
  const tags = new Set(('body main section article header footer aside nav figure figcaption div p span br hr h1 h2 h3 h4 h5 h6 blockquote pre code ol ul li dl dt dd b i u s del small em strong mark sub sup kbd samp time abbr a table caption thead tbody tfoot tr td th colgroup col details summary progress meter button label img svg g rect circle ellipse line path polyline polygon text tspan defs linearGradient radialGradient stop clipPath marker desc').split(' '));
  const attrs = new Set(('class id style title lang dir role aria-label aria-hidden open rowspan colspan scope start max min value alt width height viewBox preserveAspectRatio x y cx cy r rx ry x1 x2 y1 y2 dx dy d points transform opacity fill fill-opacity fill-rule stroke stroke-width stroke-linecap stroke-linejoin stroke-dasharray stroke-opacity text-anchor font-family font-size font-weight dominant-baseline offset stop-color stop-opacity clip-path marker-end marker-start markerWidth markerHeight orient refX refY gradientUnits gradientTransform').split(' '));
  const escape = text => text.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;');
  let nodes = 0, details = 0, size = 0;
  const parts = [];
  function write(text) {
    if ((size += text.length) > 8 * 1024 * 1024) throw Error('output limit');
    parts.push(text);
  }
  function emit(node, depth) {
    if (++nodes > 131072 || depth > 256) throw Error('document limit');
    if (node.nodeType === Node.TEXT_NODE) return write(escape(node.data));
    if (node.nodeType !== Node.ELEMENT_NODE) return;
    const tag = node.localName;
    if (tag === 'style') {
      const css = node.textContent;
      if (!css.includes('<')) write(`<style>${css}</style>`);
      return;
    }
    if (!tags.has(tag)) return;
    write(`<${tag}`);
    for (const {name, value} of node.attributes) {
      if (attrs.has(name) || (tag === 'img' && name === 'src' && /^data:image\/(png|jpeg|gif|webp);base64,/i.test(value))) {
        write(` ${name}="${escape(value)}"`);
      }
    }
    if (tag === 'details' && expand.includes(++details) && !node.hasAttribute('open')) write(' open');
    write('>');
    if (['img','br','hr','col'].includes(tag)) return;
    for (const child of node.childNodes) emit(child, depth + 1);
    write(`</${tag}>`);
  }
  for (const child of html.querySelectorAll('head > style')) emit(child, 0);
  const body = html.querySelector('body');
  if (!body) throw Error('missing body');
  emit(body, 0);
  const frame = document.createElement('iframe');
  frame.setAttribute('sandbox', '');
  frame.referrerPolicy = 'no-referrer';
  frame.style.cssText = 'display:block;border:0;width:100vw;height:100vh';
  document.body.style.margin = '0';
  frame.srcdoc = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}; frame-src 'none'"><style>:root{color-scheme:light dark}body{overflow-wrap:anywhere}img,svg{max-width:100%}</style>${parts.join('')}`;
  return new Promise(resolve => {
    frame.onload = () => resolve(details);
    document.body.append(frame);
  });
}
