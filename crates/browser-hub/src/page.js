// Runs in the page. Returns what the agent may see: visible text and the
// elements it can act on. Values of password fields and of fields the vault
// filled are never returned (browser-hub also masks known secret values).
(() => {
  const MAX_ELEMENTS = 150;
  const MAX_TEXT = 8000;
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return false;
    const s = getComputedStyle(el);
    return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
  };
  const roleOf = (el) => {
    const role = el.getAttribute('role');
    if (role) return role;
    const tag = el.tagName.toLowerCase();
    if (tag === 'a') return 'link';
    if (tag === 'button' || tag === 'summary') return 'button';
    if (tag === 'select') return 'combobox';
    if (tag === 'textarea') return 'textbox';
    if (tag === 'input') {
      const t = (el.type || 'text').toLowerCase();
      if (t === 'checkbox' || t === 'radio') return t;
      if (t === 'submit' || t === 'button' || t === 'reset' || t === 'image') return 'button';
      if (t === 'password') return 'password';
      return 'textbox';
    }
    if (el.isContentEditable) return 'textbox';
    return 'button';
  };
  const nameOf = (el) => {
    const label = el.getAttribute('aria-label') || el.getAttribute('title');
    if (label) return label;
    if (el.id) {
      const l = document.querySelector(`label[for="${CSS.escape(el.id)}"]`);
      if (l && l.innerText.trim()) return l.innerText.trim();
    }
    const wrap = el.closest('label');
    if (wrap && wrap.innerText.trim()) return wrap.innerText.trim();
    if (el.placeholder) return el.placeholder;
    if (el.tagName === 'INPUT' && ['submit', 'button'].includes(el.type)) return el.value;
    if (el.alt) return el.alt;
    const img = el.querySelector && el.querySelector('img[alt]');
    const text = (el.innerText || '').trim();
    return text || (img && img.alt) || el.getAttribute('name') || '';
  };
  const secretField = (el) =>
    el.hasAttribute('data-agent-filled') ||
    (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') ||
    (el.autocomplete || '').includes('password') ||
    (el.autocomplete || '').includes('one-time-code');

  document.querySelectorAll('[data-agent-ref]').forEach((e) => e.removeAttribute('data-agent-ref'));
  const sel =
    'a[href], button, input:not([type=hidden]), select, textarea, summary, [role=button], [role=link], ' +
    '[role=checkbox], [role=tab], [role=menuitem], [role=option], [role=switch], [contenteditable=""], [contenteditable=true]';
  const elements = [];
  let ref = 0;
  for (const el of document.querySelectorAll(sel)) {
    if (elements.length >= MAX_ELEMENTS) break;
    if (!visible(el) || el.disabled || el.getAttribute('aria-disabled') === 'true') continue;
    ref += 1;
    el.setAttribute('data-agent-ref', String(ref));
    const role = roleOf(el);
    let value = null;
    if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.tagName === 'SELECT') {
      if (role === 'checkbox' || role === 'radio') value = el.checked ? 'checked' : 'unchecked';
      else if (secretField(el)) value = el.value ? '••••' : '';
      else value = el.value;
    }
    elements.push({ ref, role, name: nameOf(el).replace(/\s+/g, ' ').slice(0, 120), value });
  }
  const text = (document.body ? document.body.innerText : '').replace(/\n{3,}/g, '\n\n').trim();
  return {
    url: location.href,
    title: document.title,
    text: text.length > MAX_TEXT ? text.slice(0, MAX_TEXT) + '\n…(truncated)' : text,
    elements,
    // A password field, or the first step of a two-step sign-in (a
    // username/email field on a page about signing in).
    login_form:
      !!document.querySelector('input[type=password], input[autocomplete~=one-time-code]') ||
      (!!document.querySelector(
        'input[autocomplete~=username], input[autocomplete~=email], input[type=email], input[name*=user i], input[name*=login i]',
      ) &&
        /sign[ -]?in|log[ -]?in|로그인/i.test(document.title + ' ' + location.pathname + ' ' + (document.querySelector('h1')?.innerText || ''))),
  };
})()
