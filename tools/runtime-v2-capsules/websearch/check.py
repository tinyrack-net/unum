# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "httpx", "websockets", "cryptography"]
# ///
"""Offline regression: disposable Core, mock_llm, dedicated Chromium, loopback TLS."""
import argparse
import asyncio
import json
import os
import resource
import secrets
import signal
import socket
import ssl
import sys
import tempfile
import threading
import time
from contextlib import AsyncExitStack
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import httpx
from playwright.async_api import async_playwright

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / 'scripts/ui'))
import capsule_refresh_live as fixture
sys.path.insert(0, str(ROOT / 'tools/pg-capsule-fixture'))
import server as pg

HOST = fixture.HOST
QUERY = '한글 + A&B'
PROVIDERS = ['www.google.com', 'html.duckduckgo.com', 'search.naver.com']
SITE = 'https://news.test'
PAGES = {
    '/search': '''<div id="search">
      <a href="https://news.test/start"><h3>First Google</h3></a>
      <a href="/url?q=https%3A%2F%2Fnews.test%2Fblog%3Futm_source%3Dg"><h3>Blog</h3></a>
      <a href="https://news.test/blog#again"><h3>Duplicate</h3></a>
      <a href="/url?q=http%3A%2F%2Fnews.test%2Fbad"><h3>Unsafe</h3></a>
      <a hidden href="https://news.test/hidden"><h3>Hidden</h3></a></div>''',
    '/html/': '''<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fnews.test%2Fblog">Blog DDG</a>
      <a class="result__a" href="https://news.test/empty">No article</a>''',
    '/search.naver': '''<a class="title_link" href="/p/crd/rd?u=https%3A%2F%2Fnews.test%2Fblog">블로그</a>
      <a class="link_tit" href="https://news.test/opaque">Opaque</a>''',
    '/blog': '''<main>Outer decoy</main><iframe src="/other"></iframe>
      <iframe id="mainFrame" src="/post"></iframe>''',
    '/post': '<div class="se-main-container">원문 <span>테스트</span><span hidden>Hidden</span></div>',
    '/other': '<article>Wrong frame</article>',
    '/story': '<nav>Menu</nav><article>Redirected story</article>',
    '/empty': '<p>Unavailable</p>',
    '/opaque': '<main>Decoy</main><iframe sandbox id="mainFrame" src="/other"></iframe>',
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        url = urlsplit(self.path)
        path = url.path
        query = parse_qs(url.query)
        self.server.seen.append((self.headers['Host'], path, query))
        if path == '/start':
            self.send_response(302)
            self.send_header('Location', '/story')
            self.end_headers()
            return
        body = PAGES.get(path)
        if query.get('q') == ['partial']:
            body = '<div id="captcha">Challenge</div>' if path == '/search' else '<p>No matches</p>'
        if query.get('where') == ['news']:
            body = ''.join(f'<a class="news_tit" href="{SITE}/news/{i}">News {i}</a>' for i in range(12))
        self.send_response(200 if body else 404)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(('<!doctype html><link rel="icon" href="data:,"><body>' + (body or '')).encode())


async def launch(pw, cleanup, work):
    pem, pin = fixture.certificate(work)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(pem)
    server = fixture.ThreadingHTTPServer((HOST, 0), Handler)
    server.seen = []
    server.socket = tls.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    server.handle_error = lambda *args: None  # speculative TLS disconnects
    threading.Thread(target=server.serve_forever, args=(.05,), daemon=True).start()
    cleanup.callback(server.server_close)
    cleanup.callback(server.shutdown)
    with socket.socket() as probe:
        probe.bind((HOST, 0))
        port = probe.getsockname()[1]
    rules = [f'MAP {host}:443 {HOST}:{server.server_port}' for host in [*PROVIDERS, 'news.test']]
    browser = await pw.chromium.launch(args=[
        f'--remote-debugging-port={port}', f'--remote-debugging-address={HOST}',
        '--no-proxy-server', '--disable-background-networking', '--disable-quic',
        '--host-resolver-rules=' + ', '.join([*rules, 'MAP * ~NOTFOUND']),
        f'--ignore-certificate-errors-spki-list={pin}'])
    cleanup.push_async_callback(browser.close)
    return browser, f'http://{HOST}:{port}', server.seen


def stack(cleanup, work, cdp, args):
    env, _ = fixture._environment({'PATH': '/usr/bin:/bin'}, work)
    env['LANG'] = 'C.UTF-8'
    directory = cleanup.enter_context(pg.cluster(work, args.root, env))
    llm = fixture._start(cleanup, work, env, 'mock_llm', [
        sys.executable, '-B', str(ROOT / 'scripts/mock_llm.py'), '--host', HOST, '--port', '0'])
    env['DATABASE_URL'] = pg.database_url(directory)
    key = work / 'vault.key'
    key.write_bytes(secrets.token_bytes(32))
    key.chmod(0o400)
    setup = secrets.token_hex(16).upper()
    env.update(CORE_SETUP_CODE=setup, VAULT_KEY_FILE=str(key), LLM_API_KEY='mock', LLM_MODEL='mock-model',
               LLM_BASE_URL=f'http://{HOST}:{llm}/v1', BROWSER_BACKEND='cdp', BROWSER_CDP_URL=cdp,
               RUST_LOG='unum_server=info')
    argv = [str(args.server), '--listen', f'{HOST}:0', '--data-dir', str(work / 'data')]
    base = f'http://{HOST}:' + fixture._start(cleanup, work, env, 'unum-server', argv, server=True)
    pg.check(urlsplit(base).port, directory)
    token = fixture.setup(base, code=setup, device='synthetic')
    api = cleanup.enter_context(httpx.Client(base_url=base, headers={'authorization': 'Bearer ' + token},
                                             timeout=60, trust_env=False))
    policy = api.get('/api/settings/policy').raise_for_status().json()
    api.put('/api/settings/policy', json={**policy, 'mode': 'auto'}).raise_for_status()
    profile = api.post('/api/browser/profiles', json={'name': 'Synthetic'}).raise_for_status().json()
    files = {name: (HERE / name).read_text('utf8') for name in ('capsule.json', 'search.js', 'server.js')}
    source = dict(format='unum-capsule-v1', title='Synthetic search', files=files)
    capsule = api.post('/api/capsules/-/import', json=source).raise_for_status().json()['id']
    path = f'/api/capsules/{capsule}/access'
    access = api.get(path).raise_for_status().json()
    access['profiles']['search'] = profile['id']
    calls = json.loads(files['capsule.json'])['tools']['search']['calls']
    assert calls == ['browser_open', 'browser_snapshot', 'browser_close']
    access['tools'].update(dict.fromkeys(calls, 'allow'))
    api.put(path, json=access).raise_for_status()
    return base, token, capsule


async def run(pw, cleanup, work, args):
    browser, cdp, seen = await launch(pw, cleanup, work)
    print('Chromium', browser.version)
    base, token, capsule = stack(cleanup, work, cdp, args)
    session = await browser.new_browser_cdp_session()
    created, closed, visited = set(), set(), set()

    def track(event):
        info = event['targetInfo']
        if info['type'] == 'page':
            created.add(info['targetId'])

            if info['url'].startswith('https://'):
                visited.add(info['targetId'])

    session.on('Target.targetCreated', track)
    session.on('Target.targetInfoChanged', track)
    session.on('Target.targetDestroyed', lambda event: closed.add(event['targetId']))
    await session.send('Target.setDiscoverTargets', {'discover': True})
    created.clear()

    engines = ['google', 'duckduckgo', 'naver']
    endpoints = dict(zip(engines, ['/search', '/html/', '/search.naver']))

    async def call(query, ranks, paths, **options):
        before = len(visited)
        first = len(seen)
        start = time.perf_counter()
        args = json.dumps(dict(capsule=capsule, tool='search', args=dict(query=query, openRanks=ranks, **options)))
        events = await fixture.chat(base, token, f'Check @call runtime_run {args} @say {{{{last}}}}')
        answer = ''.join(e['text'] for e in events if e['type'] == 'assistant_delta')
        await session.send('Target.getTargets')
        print(ascii(query), ranks, round(time.perf_counter() - start, 3), 'seconds, visited', len(visited)-before,
              'remaining', len(created - closed))
        assert answer.startswith('{'), answer[:300]
        assert 'result' in json.loads(answer), answer[:300]
        result = json.loads(answer)['result']
        requests = [path for _, path, _ in seen[first:] if path not in ('/post', '/other', '/story')]
        expected = [endpoints[e] for e in options.get('engines', engines[:2])]
        assert requests == expected + paths, requests
        assert len(visited) - before >= len(requests) and not created - closed
        return result

    result = await call(QUERY, [2, 1, 3], ['/start', '/blog', '/empty'], engines=engines)
    sections = result['sections']
    assert [s['provider'] for s in sections] == ['Google', 'DuckDuckGo', 'Naver']
    assert [[r['title'] for r in s['results']] for s in sections] == [
        ['First Google', 'Blog'], ['Blog DDG', 'No article'], ['블로그', 'Opaque']], result
    assert [r['url'] for r in result['ranked']] == [SITE + p for p in ['/blog', '/start', '/empty', '/opaque']]
    assert [s['position'] for s in result['ranked'][0]['sources']] == [2, 1, 1]
    assert [row['rank'] for row in result['opened']] == [2, 1, 3]
    story, blog, empty = result['opened']
    assert story['finalUrl'] == SITE + '/story' and story['text'] == 'Redirected story'
    assert blog['scope'] == 'iframe#mainFrame' and blog['text'] == '원문 테스트', blog
    assert empty['error'] == 'no_article'
    assert [host for host, _, q in seen if q.get('q', q.get('query')) == [QUERY]] == PROVIDERS
    assert not any(path in ['/opaque', '/bad', '/hidden', '/url', '/l/', '/p/crd/rd'] for _, path, _ in seen)
    partial = await call('partial', [2, 9], ['/opaque'], engines=engines)
    assert [s.get('error') for s in partial['sections']] == ['challenge', 'no_results', None], partial
    assert [r['error'] for r in partial['opened']] == ['frame_unavailable', 'rank_missing'], partial
    assert sections[-1]['scope'] == 'all' and seen[2][2]['where'] == ['nexearch']
    default = await call(QUERY, [], [])
    assert [s['provider'] for s in default['sections']] == ['Google', 'DuckDuckGo'] and not default['opened']
    # Identical input must visit both providers again, without earlier opened articles.
    repeated = len(seen)
    assert await call(QUERY, [], []) == default
    assert len(seen) == repeated + 2
    for section, limit in [('blog', 1), ('news', 10)]:
        result = await call(section, [], [], engines=['naver'], naverSection=section, limit=limit)
        assert seen[-1][2]['where'] == [section]
        assert len(result['sections']) == 1 and result['sections'][0]['scope'] == section
        assert len(result['ranked']) == len(result['sections'][0]['results']) == limit
    assert len(seen) == 20, len(seen)
    print('PASS', len(created), 'closed page targets;', len(seen), 'fixture requests')


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True, help='PostgreSQL 18.7 usr directory')
    parser.add_argument('--server', type=Path, required=True, help='local Linux unum-server binary')
    args = parser.parse_args()
    args.root = args.root.resolve(strict=True)
    args.server = args.server.resolve(strict=True)
    if not __debug__:
        parser.error('assertions must be enabled')
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix='unum-synthetic-', dir='/tmp'))
    print('Retaining private fixture:', work, flush=True)
    async with async_playwright() as pw:
        async with AsyncExitStack() as cleanup:
            await run(pw, cleanup, work, args)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    asyncio.run(main())
