// Runs in the page as `(login.js)(refs)`. Marks the sign-in fields of the
// current step with data-unum-login="username|password" and returns which
// it found. Never sees any value: browser-hub types the values afterwards.
//
// Only the page's structure counts (input types and autocomplete tokens),
// never its wording, so it works the same in every language. When the page
// does not mark a field, the agent names it by element number (`refs`).
// Every other step (choosing a method, entering a code, approving on a
// device) is the agent's to read and handle.
(refs) => {
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const s = getComputedStyle(el);
    return r.width > 1 && r.height > 1 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const usable = (el) => el && el.tagName === 'INPUT' && visible(el) && !el.disabled && !el.readOnly;
  const type = (el) => (el.type || 'text').toLowerCase();
  const tokens = (el) => (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
  const textLike = (el) => ['text', 'email', 'tel', ''].includes(type(el));
  const byRef = (r) => (r == null ? null : document.querySelector(`[data-unum-ref="${Number(r)}"]`));
  document.querySelectorAll('[data-unum-login]').forEach((e) => e.removeAttribute('data-unum-login'));

  const inputs = [...document.querySelectorAll('input')].filter(usable);
  let password = byRef(refs && refs.password);
  if (refs && refs.password != null && !(usable(password) && type(password) === 'password')) {
    return { error: 'the password element is not a password field' };
  }
  password = password || inputs.find((el) => type(el) === 'password' && !el.value);

  let username = byRef(refs && refs.username);
  if (refs && refs.username != null && !(usable(username) && textLike(username))) {
    return { error: 'the username element is not a text field' };
  }
  // Fields the caller named are the whole step: never guess another one.
  const named = refs && (refs.username != null || refs.password != null);
  if (!username && !named) {
    const marked = (el) =>
      textLike(el) && (type(el) === 'email' || tokens(el).some((t) => t === 'username' || t === 'email'));
    const scope = password ? password.form : null;
    const before = (el) => !password || el.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING;
    const candidates = inputs.filter((el) => textLike(el) && before(el) && (!scope || el.form === scope));
    username =
      candidates.find(marked) ||
      // A form with a password field and exactly one text field before it.
      (password && candidates.length === 1 ? candidates[0] : null);
  }

  const found = {};
  if (password) {
    password.setAttribute('data-unum-login', 'password');
    found.password = true;
  }
  if (username && !username.value) {
    username.setAttribute('data-unum-login', 'username');
    found.username = true;
  }
  return found;
}
