import { collect, InputError } from './radar.js';

export default {
  async fetch(request, env) {
    const {pathname} = new URL(request.url);
    if (!pathname.startsWith('/api/')) return env.ASSETS.fetch(request);
    if (request.method !== 'POST' || pathname !== '/api/collect') {
      return Response.json({ok:false, error:'Unknown endpoint'}, {status:404});
    }
    try {
      const data = await request.json().catch(() => null);
      if (!data || Object.keys(data).some(k => k !== 'sources')) throw new InputError('Expected sources');
      return Response.json(await collect(data, env));
    } catch (error) {
      if (!(error instanceof InputError)) throw error;
      return Response.json({ok:false, error:error.message}, {status:400});
    }
  }
};
