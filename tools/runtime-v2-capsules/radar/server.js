import { setup, collect, search, update, InputError } from './radar.js';

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!url.pathname.startsWith('/api/')) return env.ASSETS.fetch(request);
    try {
      switch (`${request.method} ${url.pathname}`) {
        case 'POST /api/setup': return Response.json(await setup(env.db));
        case 'GET /api/search': return Response.json(await search(Object.fromEntries(url.searchParams), env));
        case 'POST /api/collect':
        case 'POST /api/update': {
          const data = await request.json().catch(() => null);
          if (!data || typeof data !== 'object') throw new InputError('Expected JSON object');
          const action = url.pathname === '/api/collect' ? collect : update;
          return Response.json(await action(data, env));
        }
        default: return Response.json({ok:false, error:'Unknown endpoint'}, {status:404});
      }
    } catch (error) {
      if (!(error instanceof InputError)) throw error; // host rolls back unexpected failures
      return Response.json({ok:false, error:error.message}, {status:400});
    }
  }
};