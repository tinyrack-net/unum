// Runs only in unum-operations. Never annotate, hide, focus or remove site nodes.
// Keep DOM identities and unredacted comparison keys in this world only.
const layers = (() => {
  const state = globalThis.__unumLayers ??= {last:new WeakMap(), nodes:new WeakMap(), next:0};
  const identity = e => {
    if (!state.nodes.has(e)) state.nodes.set(e, ++state.next);
    return state.nodes.get(e);
  };
  const uuid = () => {
    // randomUUID is unavailable on insecure HTTP pages.
    const b = crypto.getRandomValues(new Uint8Array(16));
    b[6] = b[6] & 15 | 64;
    b[8] = b[8] & 63 | 128;
    return Array.from(b, x => x.toString(16).padStart(2,'0')).join('');
  };
  const excluded = 'input,textarea,select,option,output,iframe,frame,object,embed,script,style,template,noscript,[contenteditable],[hidden],[inert],[aria-hidden=true],[data-unum-filled],[data-unum-private],[data-private],[autocomplete~=one-time-code],[role=textbox]';
  const buttons = 'button,a[href],[role=button]';
  const visible = e => e.checkVisibility({opacityProperty:true, visibilityProperty:true}) &&
    !e.closest('[hidden],[inert],[aria-hidden=true]') && getComputedStyle(e).pointerEvents !== 'none';
  const center = e => {
    const b = e.getBoundingClientRect();
    return b.width && b.height ? document.elementFromPoint(b.x+b.width/2,b.y+b.height/2) : null;
  };
  const text = (root, label, review) => {
    // Never use innerText, accessible names, attributes or form values. Only
    // sample painted text nodes in this document; skip clipped/covered text.
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    const range = new Range();
    let result = '', count = 0;
    for (let n; n = walker.nextNode();) {
      if (++count > 512 || n.length + result.length > 8192) return null;
      const p = n.parentElement;
      if (!p || !n.data.trim() || (!label && p.closest(buttons))) continue;
      if (!visible(p) || p.closest(excluded)) {
        review.complete = false;
        continue;
      }
      const css = getComputedStyle(p);
      range.selectNodeContents(n);
      const rects = Array.from(range.getClientRects());
      if (parseFloat(css.fontSize) < 2 || (css.color.startsWith('rgba(') && css.color.endsWith(', 0)')) ||
          (css.webkitTextSecurity && css.webkitTextSecurity !== 'none') || !rects.length || rects.length>64 ||
          !rects.every(b => b.width && b.height && b.x>=0 && b.y>=0 && b.right<=innerWidth && b.bottom<=innerHeight &&
            [.02,.5,.98].every(f => document.elementFromPoint(b.x+b.width*f,b.y+b.height/2) === p))) {
        review.complete = false;
        continue;
      }
      result += ' ' + n.data;
    }
    return result.trim();
  };
  const modal = 'dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true],:popover-open';
  const hint = e => `${e.id} ${e.getAttribute('class') || ''}`.toLowerCase();
  const loading = e => e.matches('[aria-busy=true],[role=progressbar],progress') ||
    /loading|spinner|busy-mask|blockui/.test(hint(e));
  const transient = hit => {
    for (let e=hit; e && e!==document.body; e=e.parentElement) {
      if (e.matches(modal)) return false;
      if (loading(e) || e.querySelector('[role=progressbar],.spinner,.loading')) return true;
    }
    return false;
  };
  const scan = binding => {
    if (window !== top || location.href !== binding.url) return null;
    const candidates = [];
    const target = state.failed?.deref();
    const hit = target?.isConnected && visible(target) ? center(target) : null;
    const cover = hit && !target.contains(hit) && !hit.matches('html,body') ? hit : null;
    if (!cover) state.failed = null;
    const all = document.querySelectorAll('body *');
    if (all.length > 50000) return null;
    for (const e of all) {
      const h = hint(e);
      const semantic = e.matches(modal);
      const popup = /popup|pop-up|pop[-_](wrap|layer|box)|layer[-_]?pop|modal|dialog|alert-box/.test(h);
      const challenge = /captcha|challenge/.test(h);
      const banner = /banner|cookie[-_]?consent/.test(h) || e.matches('[role=banner],[role=alert]');
      const busy = loading(e);
      const shade = /overlay|backdrop|dimmer|scrim|mask/.test(h);
      const css = getComputedStyle(e);
      const floating = ['absolute','fixed','sticky'].includes(css.position);
      if (!semantic && !busy && !challenge && !floating && !popup && !shade && !banner) continue;
      if (!visible(e)) continue;
      const b = e.getBoundingClientRect();
      const width = Math.min(innerWidth,b.right)-Math.max(0,b.left);
      const height = Math.min(innerHeight,b.bottom)-Math.max(0,b.top);
      if (width <= 0 || height <= 0) continue;
      const large = width*height >= innerWidth*innerHeight*.55;
      const controls = !!e.querySelector(buttons);
      let kind;
      if (challenge) kind = 'challenge';
      else if (semantic) kind = 'modal';
      else if (busy) kind = 'loading';
      else if (banner && (floating || controls)) kind = 'banner';
      else if (popup && (floating || controls)) kind = 'modal';
      else if (shade || (large && floating && (css.position==='fixed' || Number(css.zIndex)>0))) kind = 'overlay';
      else if (floating && controls && Number(css.zIndex)>0 && !e.matches('header,nav,footer')) kind = 'banner';
      else continue;
      candidates.push({e,kind,large,b,semantic});
      if (candidates.length > 128) return null;
    }
    // Prefer a dialog to its decorative wrapper. A separate full-screen
    // backdrop can still be the actual intercepting element.
    const list = candidates.filter(x => !candidates.some(y => y!==x && (
      (y.e.contains(x.e) && (y.semantic && !x.semantic || y.kind===x.kind && !x.semantic)) ||
      (x.e.contains(y.e) && !x.semantic && y.semantic))));
    if (cover && !list.some(x=>x.e.contains(cover)))
      list.push({e:cover,kind:'overlay',b:cover.getBoundingClientRect(),actual:true});
    for (const x of list) {
      const {e,b} = x;
      const at = document.elementsFromPoint((Math.max(0,b.left)+Math.min(innerWidth,b.right))/2,
        (Math.max(0,b.top)+Math.min(innerHeight,b.bottom))/2);
      x.depth = at.findIndex(n=>e.contains(n));
      x.active = x.depth===0;
      x.actual ||= !!cover && e.contains(cover);
      x.z = Number(getComputedStyle(e).zIndex)||0;
      x.blocking = !!(x.actual || x.large || x.kind!=='banner' || x.semantic);
    }
    list.reverse().sort((a,b)=>Number(b.active)-Number(a.active) || Number(b.e.matches(':modal'))-Number(a.e.matches(':modal')) ||
      Number(b.blocking)-Number(a.blocking) || Number(b.actual)-Number(a.actual) || b.z-a.z || a.depth-b.depth);
    // A Vue component can reuse both the layer and its button. Invalidate
    // a reviewed instance on close/reopen or replacement between polls,
    // even when it renders exactly the same strings again.
    state.observer?.disconnect();
    state.observer = new MutationObserver(records => {
      for (const record of records) {
        for (let e=record.target; e; e=e.parentElement) state.last.delete(e);
      }
    });
    const next = new WeakMap();
    state.actions = [];
    const rows = list.slice(0,12).map(({e,kind,blocking,active},i)=>{
      const review = {complete:!e.closest(excluded) && !e.querySelector(excluded)};
      const message = text(e,false,review);
      const actions = [], revisions = [];
      const controls = e.querySelectorAll(buttons);
      if (!i && active && message!==null && controls.length<=32 && !['challenge','loading'].includes(kind)) {
        for (const a of controls) {
          if (!(a instanceof HTMLElement) || a.closest(excluded+',:disabled,[aria-disabled=true]') ||
              !visible(a) || !a.contains(center(a))) continue;
          const label = text(a,true,review);
          if (label===null) review.complete = false;
          if (!label) continue;
          revisions.push([identity(a),label,a.href,a.type,a.name,a.formAction,a.formMethod,a.formTarget,
            a.form?.getAttribute('action'),a.form?.getAttribute('method'),a.getAttribute('onclick')]);
          actions.push(label);
          state.actions.push(new WeakRef(a));
        }
      }
      if (!review.complete) {
        actions.length = 0;
        if (!i) state.actions.length = 0;
      }
      const key = JSON.stringify([binding,kind,message,revisions,blocking,review.complete]);
      const old = state.last.get(e);
      const id = old?.key===key ? old.id : uuid();
      state.observer.observe(e, {subtree:true, childList:true, characterData:true, attributes:true,
        attributeFilter:['open','hidden','aria-hidden','disabled','aria-disabled','inert','class','style']});
      next.set(e,{key,id});
      return {id,kind,message:message||'',actions,blocking};
    });
    state.last = next;
    return rows;
  };
  // CDP resolves nodes in their own frame. Recheck every embedding boundary
  // in the isolated world, including open roots inside parent documents.
  const scope = (e, focused=false) => {
    if (!e.isConnected || e.ownerDocument!==document || e.matches('iframe,frame,object,embed,:disabled')) return null;
    const frames = [];
    for (let w=window;;) {
      for (;;) {
        const root = e.getRootNode();
        if (focused && root.activeElement!==e) return null;
        if (e.closest('[inert],[aria-disabled=true]')) return null;
        if (window!==top && (e.closest('a[download],input[type=file]') ||
            e.closest('label')?.control?.matches('input[type=file]'))) return null;
        if (root===w.document) break;
        if (root.mode!=='open') return null;
        e = root.host;
      }
      if (w===top) return frames;
      const frame = w.frameElement;
      if (!frame || frame.localName!=='iframe' || frame.contentDocument!==w.document ||
          w.origin==='null' || w.origin!==w.parent.origin) return null;
      frames.push(frame);
      e = frame;
      w = w.parent;
    }
  };
  const point = (e, scroll=true) => {
    const frames = scope(e);
    if (!frames) return null;
    if (scroll) e.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
    const box = e.getBoundingClientRect();
    if (!box.width || !box.height) return null;
    let x = box.left+box.width/2, y = box.top+box.height/2;
    const hit = node => {
      if (!node.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
      for (;;) {
        const root = node.getRootNode();
        const at = root.elementFromPoint(x,y);
        if (!at || !(node===e ? node.contains(at) : node===at)) return false;
        if (!root.host) return true;
        node = root.host;
      }
    };
    if (!hit(e)) return layers.blocked(e);
    for (const frame of frames) {
      const b = frame.getBoundingClientRect();
      const css = frame.ownerDocument.defaultView.getComputedStyle(frame);
      if (!frame.offsetWidth || !frame.offsetHeight) return null;
      x = b.left+(frame.clientLeft+parseFloat(css.paddingLeft)+x)*b.width/frame.offsetWidth;
      y = b.top+(frame.clientTop+parseFloat(css.paddingTop)+y)*b.height/frame.offsetHeight;
      if (!hit(frame)) return layers.blocked(e);
    }
    return [x,y];
  };
  return {scope, point, scan, transient, blocked:e=>{state.failed=new WeakRef(e);return 'obscured';},
    valid:(binding,id,e)=>scan(binding)?.[0]?.id===id && state.actions.some(ref=>ref.deref()===e)};
})();
