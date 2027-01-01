import { expenses } from './lib/expenses.js';

const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    const api = path === '/api/expenses';
    if (!api && path !== '/') {
      return request.method === 'GET' ? env.ASSETS.fetch(request) : new Response('찾을 수 없습니다.', { status: 404 });
    }

    if (request.method !== 'GET' && request.method !== 'POST') return new Response(null, {status:405});
    let input = [];
    if (request.method === 'POST') {
      const fields = await request.json().catch(() => null);
      input = api ? fields?.items : [{item:fields?.item, amount:Number(fields?.amount)}];
    }
    const result = expenses(input);
    if (api) return Response.json(result, {status:result.error ? 400 : 200});
    const {total = 0, items = [], error} = result;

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
