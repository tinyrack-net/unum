import { addExpense, expenses } from './lib/expenses.js';

const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    const api = path === '/api/expenses';
    if (!api && path !== '/') {
      return request.method === 'GET' ? env.ASSETS.fetch(request) : new Response('찾을 수 없습니다.', { status: 404 });
    }

    let error = '';
    if (request.method === 'POST') {
      let fields;
      try {
        fields = await request.json();
      } catch {
        error = 'JSON 형식을 확인하세요.';
      }
      if (!error) error = await addExpense(env, fields);
      if (api && error) return Response.json({ error }, { status: 400 });
    }
    const { total, items } = await expenses(env);
    if (api) return Response.json({ total, items });

    // Fetch the template with GET even when rendering a submitted form.
    const template = await env.ASSETS.fetch(new Request(request.url));
    const rows = items.map(({ item, amount }) => `<li>${escape(item)} · ${amount}원</li>`).join('');
    const html = (await template.text())
      .replace('{{TOTAL}}', String(total))
      .replace('{{WARNING}}', error ? `<p>${error}</p>` : '')
      .replace('{{ROWS}}', () => rows || '<li>아직 지출이 없습니다.</li>');
    return new Response(html, { headers: { 'content-type': 'text/html' } });
  },
};
