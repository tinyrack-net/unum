async step => {
  const find = () => {
    if (!step.selector.startsWith('agent:')) return document.querySelector(step.selector);
    const {role,name,text}=JSON.parse(step.selector.slice(6));
    const normalize = s => (s ?? '').trim().replace(/\s+/g,' ');
    const visible = e => e.getClientRects().length && getComputedStyle(e).visibility === 'visible' && !e.closest('[aria-hidden=true], [inert], [hidden]');
    const implicit = e => {
      if (e.matches('a[href]')) return 'link';
      if (e.matches('h1,h2,h3,h4,h5,h6')) return 'heading';
      if (e.matches('button,input[type=button],input[type=submit]')) return 'button';
      if (e.matches('input[type=checkbox],input[type=radio]')) return e.type;
      if (e.matches('input[type=search]')) return 'searchbox';
      if (e.matches('input:not([type]),input[type=text],input[type=email],textarea')) return 'textbox';
      return {SELECT:'combobox',OPTION:'option',IMG:'img',ARTICLE:'article',NAV:'navigation',MAIN:'main',UL:'list',OL:'list',LI:'listitem',TABLE:'table',TR:'row',TD:'cell'}[e.tagName];
    };
    const label = e => (e.getAttribute('aria-labelledby')||'').split(/\s+/).map(id=>document.getElementById(id)?.textContent).join(' ').trim() || e.getAttribute('aria-label') || Array.from(e.labels??[],l=>l.innerText).join(' ') || e.alt || e.innerText || e.title;
    if (typeof role!=='string' && typeof text!=='string') throw Error('Expected role or text');
    const matches = Array.from(document.querySelectorAll('body *')).filter(e=>visible(e) && (text!==undefined ? normalize(e.innerText)===normalize(text) && !Array.from(e.children).some(c=>visible(c)&&normalize(c.innerText)===normalize(text)) : (e.getAttribute('role')||implicit(e))===role && (name===undefined || normalize(label(e))===normalize(name))));
    if (matches.length>1) throw Error('Ambiguous locator');
    return matches[0];
  };
  const read = (el, key) => {
    if (!el) return null;
    if (el.closest('input,textarea,script,style,noscript,[data-agent-filled]')) throw Error('Protected element');
    if (key == null) return (el.innerText ?? '').trim().slice(0, 16384);
    if (!['href', 'src', 'title', 'alt', 'aria-label', 'datetime', 'id', 'class'].includes(key)) throw Error('Unsupported attribute');
    return el.getAttribute(key)?.slice(0,4096) ?? null;
  };
  switch (step.op) {
    case 'exists': return !!find();
    case 'wait_url': case 'wait': {
      const until = performance.now() + 5000;
      while (step.op === 'wait' ? !find() : location.href !== step.url) {
        if (performance.now() > until) throw Error('Timeout waiting for ' + (step.selector ?? step.url));
        await new Promise(resolve => setTimeout(resolve, 80));
      }
      return true;
    }
    case 'scroll': window.scrollBy(0, innerHeight * (step.down ? 0.8 : -0.8)); return null;
    case 'extract': {
      const rows = document.querySelectorAll(step.selector);
      if (rows.length > 500 || Object.keys(step.fields).length > 24) throw Error('Narrow the selection');
      let size = 0;
      return Array.from(rows, row => Object.fromEntries(Object.entries(step.fields).map(([name, field]) => {
        const value = read(field.selector ? row.querySelector(field.selector) : row, field.attribute);
        if ((size += value?.length ?? 0) > 512 * 1024) throw Error('Too much text');
        return [name, value];
      })));
    }
  }
  const el = find();
  if (!el) throw Error('Element not found: ' + step.selector);
  if (step.op === 'read') return read(el, step.attribute);
  if (el.matches('input[type=password],input[type=file],[autocomplete=one-time-code],[data-agent-filled]')) throw Error('Protected element');
  if (step.op === 'click') { el.click(); return null; }
  if (step.op === 'select' ? !el.matches('select') : !el.matches('input:not([type]),input[type=text],input[type=search],textarea')) throw Error('Not an editable control');
  el.focus(); el.value = step.text;
  for (const type of ['input','change']) el.dispatchEvent(new Event(type, {bubbles:true}));
  return null;
}
