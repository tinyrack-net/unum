Minimal browser counter. Use these as the four entries of `files`.

`server.js`
```js
export default {async fetch(r,env){
  if (new URL(r.url).pathname !== '/api/count') return new Response('Not found',{status:404});
  let n = await env.storage.get('n') ?? 0;
  if (r.method==='POST') await env.storage.set('n', ++n);
  return Response.json({n});
}};
```
`public/app.html`: `<button id="add" disabled>+</button><output id="n"></output>`

`public/app.css`: `body{font:1rem system-ui}`

`public/app.js`
```js
const add = document.querySelector('#add'), n = document.querySelector('#n');
async function refresh(method){
  add.disabled = true;
  const r = await fetch('/api/count',{method});
  if (!r.ok) throw Error('Reload to check state');
  n.textContent = (await r.json()).n;
  add.disabled = false;
}
add.onclick = () => refresh('POST');
refresh('GET');
```
