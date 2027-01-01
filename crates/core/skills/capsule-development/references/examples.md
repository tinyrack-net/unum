## Stateless browser calculator

Use these four entries in `files`. Every click sends both operands. The response is displayed only on the current page.

`server.js`
```js
export default {
  async fetch(request, env) {
    if (new URL(request.url).pathname !== '/api/add') return env.ASSETS.fetch(request);
    if (request.method !== 'POST') return new Response(null, {status:405});
    const input = await request.json().catch(() => null);
    const a = input?.a, b = input?.b;
    if (!Number.isSafeInteger(a) || !Number.isSafeInteger(b) || !Number.isSafeInteger(a + b)) {
      return Response.json({error:'Enter two integers with a safe sum.'}, {status:400});
    }
    return Response.json({sum:a + b});
  }
};
```

`public/app.html`
```html
<form id="calc">
  <label>First number <input id="a" type="number" step="1" required></label>
  <label>Second number <input id="b" type="number" step="1" required></label>
  <button id="add">Add</button>
  <output id="total" for="a b"></output>
</form>
```

`public/app.css`
```css
body { font: 1rem system-ui; color-scheme: light dark; }
form, label { display: grid; gap: .5rem; }
input, button { min-width: 0; padding: .6rem; font: inherit; }
```

`public/app.js`
```js
const form = document.querySelector('#calc');
const total = document.querySelector('#total');
form.oninput = () => { total.textContent = ''; };
form.onsubmit = async event => {
  event.preventDefault();
  const a = document.querySelector('#a').valueAsNumber;
  const b = document.querySelector('#b').valueAsNumber;
  for (const field of form.querySelectorAll('input, button')) field.disabled = true;
  total.textContent = 'Calculating…';
  try {
    const response = await fetch('/api/add', {
      method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({a,b})
    });
    const data = await response.json();
    total.textContent = response.ok ? String(data.sum) : 'Check both numbers.';
  } catch {
    total.textContent = 'Calculation unavailable.';
  } finally {
    for (const field of form.querySelectorAll('input, button')) field.disabled = false;
  }
};
```

POST `{"a":2,"b":5}` returns `{"sum":7}`. A second POST with `{"a":1,"b":3}` returns `{"sum":4}`, not 11. Omitting either operand returns HTTP 400.
