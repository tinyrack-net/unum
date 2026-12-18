// Runs in the page. Finds the next sign-in fields to fill and marks them with
// data-agent-login="username|password|otp". Never sees any value: browser-hub
// types the values into the marked fields afterwards.
(() => {
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const s = getComputedStyle(el);
    return r.width > 1 && r.height > 1 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const inputs = [...document.querySelectorAll('input')].filter(
    (el) => visible(el) && !el.disabled && !el.readOnly,
  );
  const hint = (el) => `${el.name} ${el.id} ${el.autocomplete} ${el.placeholder} ${el.getAttribute('aria-label') || ''}`;
  document.querySelectorAll('[data-agent-login]').forEach((e) => e.removeAttribute('data-agent-login'));

  const otp = inputs.find(
    (el) =>
      !el.value &&
      (el.autocomplete === 'one-time-code' ||
        /\b(otp|totp|2fa|mfa|one.?time|verification.?code|auth.?code)\b/i.test(hint(el)) ||
        (/code/i.test(hint(el)) && (el.inputMode === 'numeric' || el.maxLength === 6))),
  );
  const password = inputs.find((el) => el !== otp && el.type === 'password' && !el.value);
  const userLike = (el) =>
    ['text', 'email', 'tel', ''].includes(el.type) &&
    el !== otp &&
    (/username|email/.test(el.autocomplete) ||
      el.type === 'email' ||
      /user|email|login|account|identifier|e-mail|아이디|이메일/i.test(hint(el)));
  // The username field comes before the password field when both are there.
  const before = (a, b) => !b || a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING;
  const username = inputs.find((el) => userLike(el) && before(el, password));

  const marked = {};
  const mark = (el, kind) => {
    if (!el) return;
    el.setAttribute('data-agent-login', kind);
    marked[kind] = true;
  };
  if (password) {
    mark(password, 'password');
    if (username && !username.value) mark(username, 'username');
    if (otp && otp.form === password.form) mark(otp, 'otp');
  } else if (otp) {
    mark(otp, 'otp');
  } else if (username && !username.value) {
    // First step of a two-step form (username, then password).
    mark(username, 'username');
  }

  // What to press afterwards: the form's submit button, or a likely button.
  const target = document.querySelector('[data-agent-login]');
  if (target) {
    const scope = target.form || document;
    const buttons = [...scope.querySelectorAll('button, input[type=submit], [role=button]')].filter(visible);
    const submit =
      buttons.find((b) => b.type === 'submit') ||
      buttons.find((b) =>
        /^(sign ?in|log ?in|next|continue|submit|verify|로그인|다음|계속|확인)$/i.test(
          (b.innerText || b.value || '').trim(),
        ),
      );
    if (submit) submit.setAttribute('data-agent-login', 'submit');
    marked.submit = !!submit;
  }
  return marked;
})()
